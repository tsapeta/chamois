/*
 * Chamois Opt-In ARM64 Runtime JIT (Sources/CChamoisABI/JIT.c)
 * @ref LLP 0004#opt-in-arm64-runtime-jit -- Opt-in ARM64 JIT platform gating, dual-entry ABI, GC/bailout soundness, and checkpoint reset
 *
 * Strictly opt-in (compiled only on macOS/Linux ARM64 when CH_ENABLE_JIT=1, and off at
 * runtime unless JSVM.jitEnabled = true / `--jit`). Compiles warm Chamois functions directly
 * from bytecode + live ChPic4 inline caches into native ARM64 machine code using the exact
 * ChAotFn ABI (`int32_t (*)(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet)`).
 *
 * Key architecture features:
 *   - Dual entry points: public ChAotFn wrapper at +0 bytes and fast JIT-to-JIT entry at
 *     +128 bytes (reuses VM-global pinned registers x19, x23, x26, x27, x28 and returns
 *     value directly in x1 with status in w0).
 *   - 4-entry polymorphic baked PICs + dynamic inline fallback for unwarmed sites.
 *   - Inline nursery bump allocation for NEW_OBJECT, NEW_ARRAY, ARRAY_PUSH, NEW_CLOSURE,
 *     and CONSTRUCT (guarded by gcStress == 0).
 *   - Hardware FJCVTZS bitwise ops, per-basic-block KnownNum tag-check elimination, and
 *     guarded inner numeric loop specialization (d8..d13 unboxed doubles + hoisted
 *     PACKED_DOUBLE / PACKED_SV / TypedArray data pointers and lengths with exact bailout).
 *   - Zero bytes on iOS / tvOS / visionOS / watchOS / Windows (compiled to tiny stubs).
 */

#include "include/DispatchABI.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

#if defined(CH_ENABLE_JIT) && defined(__aarch64__) && !defined(_WIN32)
#  if defined(__APPLE__)
#    include <TargetConditionals.h>
#    if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
#      define CH_JIT_ACTIVE 0
#    else
#      define CH_JIT_ACTIVE 1
#      include <sys/mman.h>
#      include <pthread.h>
#      include <libkern/OSCacheControl.h>
#    endif
#  elif defined(__linux__)
#    define CH_JIT_ACTIVE 1
#    include <sys/mman.h>
#  else
#    define CH_JIT_ACTIVE 0
#  endif
#else
#  define CH_JIT_ACTIVE 0
#endif

#if !CH_JIT_ACTIVE

int32_t chamois_jit_is_supported(void) { return 0; }
void chamois_jit_init(ChVmState *vm) { (void)vm; }
void chamois_jit_destroy(ChVmState *vm) { (void)vm; }
void chamois_jit_reset(ChVmState *vm) { (void)vm; }
void chamois_jit_record_event(ChVmState *vm, uint32_t fnId, uint32_t eventKind) {
    (void)vm; (void)fnId; (void)eventKind;
}
int32_t chamois_jit_compile_fn(ChVmState *vm, uint32_t fnId) {
    (void)vm; (void)fnId; return 0;
}

#else /* CH_JIT_ACTIVE == 1 */

/* -------------------------------------------------------------------------
 * Executable Code Arena & VM-Scoped JIT State
 * ------------------------------------------------------------------------- */

#define CH_JIT_CHUNK_SIZE        (4u * 1024u * 1024u)
#define CH_JIT_DEFAULT_THRESHOLD 128u
#define CH_JIT_MAX_CODE_LEN      16384u
#define CH_JIT_HOT_DONE          0xFFFFu
#define CH_JIT_FAST_ENTRY_WORDS  32u
#define CH_JIT_FAST_ENTRY_BYTES  (CH_JIT_FAST_ENTRY_WORDS * 4u) /* 128 bytes */

typedef struct ChJitChunk {
    struct ChJitChunk *next;
    uint8_t *base;
    size_t size;
    size_t used;
} ChJitChunk;

typedef struct ChJitDataBlock {
    struct ChJitDataBlock *next;
    void *ptr;
} ChJitDataBlock;

typedef struct {
    ChJitChunk *chunks;
    ChJitDataBlock *dataBlocks;
    uint16_t *hotness;
    uint32_t hotnessCap;
    uint32_t compiledCount;
    uint32_t compileDepth;
} ChJitState;

static void ch_jit_free_chunks(ChJitState *st) {
    ChJitChunk *c = st->chunks;
    while (c != NULL) {
        ChJitChunk *nxt = c->next;
        if (c->base != NULL) munmap(c->base, c->size);
        free(c);
        c = nxt;
    }
    st->chunks = NULL;
    ChJitDataBlock *d = st->dataBlocks;
    while (d != NULL) {
        ChJitDataBlock *nxt = d->next;
        free(d->ptr);
        free(d);
        d = nxt;
    }
    st->dataBlocks = NULL;
}

static void *ch_jit_alloc_data(ChJitState *st, size_t bytes) {
    void *p = malloc(bytes);
    if (!p) return NULL;
    ChJitDataBlock *b = (ChJitDataBlock *)malloc(sizeof(ChJitDataBlock));
    if (!b) { free(p); return NULL; }
    b->ptr = p;
    b->next = st->dataBlocks;
    st->dataBlocks = b;
    return p;
}

static uint8_t *ch_jit_commit_code(ChJitState *st, const uint32_t *words, size_t wordCount) {
    size_t byteLen = wordCount * 4u;
    size_t alignedLen = (byteLen + 15u) & ~(size_t)15u;
    if (alignedLen == 0u) return NULL;

#if defined(__APPLE__)
    ChJitChunk *c = st->chunks;
    if (c == NULL || c->used + alignedLen > c->size) {
        size_t allocSz = alignedLen > CH_JIT_CHUNK_SIZE ? ((alignedLen + 16383u) & ~(size_t)16383u) : CH_JIT_CHUNK_SIZE;
        void *mem = mmap(NULL, allocSz, PROT_READ | PROT_WRITE | PROT_EXEC,
                         MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT, -1, 0);
        if (mem == MAP_FAILED) return NULL;
        c = (ChJitChunk *)malloc(sizeof(ChJitChunk));
        if (!c) { munmap(mem, allocSz); return NULL; }
        c->base = (uint8_t *)mem;
        c->size = allocSz;
        c->used = 0;
        c->next = st->chunks;
        st->chunks = c;
    }
    uint8_t *dst = c->base + c->used;
    pthread_jit_write_protect_np(0);
    memcpy(dst, words, byteLen);
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(dst, byteLen);
    c->used += alignedLen;
    return dst;
#else
    size_t pageSz = 4096u;
    size_t allocSz = (alignedLen + pageSz - 1u) & ~(pageSz - 1u);
    void *mem = mmap(NULL, allocSz, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) return NULL;
    memcpy(mem, words, byteLen);
    if (mprotect(mem, allocSz, PROT_READ | PROT_EXEC) != 0) {
        munmap(mem, allocSz);
        return NULL;
    }
    __builtin___clear_cache((char *)mem, (char *)mem + byteLen);
    ChJitChunk *c = (ChJitChunk *)malloc(sizeof(ChJitChunk));
    if (!c) { munmap(mem, allocSz); return NULL; }
    c->base = (uint8_t *)mem;
    c->size = allocSz;
    c->used = allocSz;
    c->next = st->chunks;
    st->chunks = c;
    return (uint8_t *)mem;
#endif
}

/* -------------------------------------------------------------------------
 * C Slow-Path Helpers Called from JIT Machine Code (Shared ChJitHelpers Table)
 * ------------------------------------------------------------------------- */

typedef struct {
    int32_t (*dispatchInterpreted)(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet);
    int32_t (*fuelTick)(ChVmState *vm);
    int32_t (*loadStr)(ChVmState *vm, ChCallFrame *fp, uint32_t strIdx, uint64_t *outVal);
    int32_t (*opAdd)(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*opBinary)(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*opUnaryNum)(ChVmState *vm, uint32_t op, uint64_t val, uint64_t *outVal);
    int32_t (*opCompare)(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*toBool)(ChVmState *vm, uint64_t val);
    int32_t (*newObject)(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal);
    int32_t (*newArray)(ChVmState *vm, uint32_t len, uint32_t elemKind, uint64_t *outVal);
    int32_t (*newObjBuf)(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal);
    int32_t (*newArrBuf)(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal);
    uint32_t (*switchInt)(uint64_t val, int32_t minVal, uint32_t range);
    int32_t (*switchStr)(ChVmState *vm, ChCallFrame *fp, uint64_t discVal, const uint32_t *payload, uint32_t log2Sz, uint32_t *outSlot);
    int32_t (*getProp)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*setProp)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t rawAtom, uint64_t val, ChPic4 *ic);
    int32_t (*getElem)(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t *outVal);
    int32_t (*setElem)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t val);
    int32_t (*getLength)(ChVmState *vm, uint64_t obj, uint64_t *outVal);
    int32_t (*arrayPush)(ChVmState *vm, uint64_t arr, uint64_t val);
    int32_t (*newClosure)(ChVmState *vm, ChCallFrame *fp, uint32_t bx, uint64_t *outVal);
    int32_t (*setClUpval)(ChVmState *vm, uint64_t clVal, uint32_t idx, uint64_t val);
    int32_t (*newCell)(ChVmState *vm, uint64_t initVal, uint64_t *outVal);
    int32_t (*storeCell)(ChVmState *vm, uint64_t cellVal, uint64_t val, uint32_t checkTdz);
    int32_t (*tdzThrow)(ChVmState *vm);
    int32_t (*getGlobal)(ChVmState *vm, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*setGlobal)(ChVmState *vm, uint32_t atomId, uint64_t val, ChPic4 *ic);
    int32_t (*call)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*callMethod)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t thisVal, uint32_t atomId, ChPic4 *ic, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*construct)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t ctor, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    uint64_t (*typeOf)(ChVmState *vm, uint64_t val);
    int32_t (*loadThisSloppy)(ChVmState *vm, ChCallFrame *fp, uint64_t *outVal);
    int32_t (*instanceOf)(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*setProto)(ChVmState *vm, uint64_t obj, uint64_t proto);
    int32_t (*superInit)(ChVmState *vm, uint64_t inst, uint64_t targetCtor, uint64_t *outVal);
    int32_t (*loadArguments)(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal);
    uint64_t (*unpackSv)(const uint8_t *cage, uint32_t sv);
    int32_t (*regexpTest)(ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal);
    int32_t (*regexpExec)(ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint32_t dstIsDead, uint64_t *outVal);
    int32_t (*strReplace)(ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint64_t arg1, uint32_t dstIsDead, uint64_t *outVal);
} ChJitHelpers;

static int32_t jit_h_dispatch_interp(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet) {
    return ch_slow_dispatch_interpreted(vm, fp, outRet);
}

static int32_t jit_h_fuel_tick(ChVmState *vm) {
    vm->fuelSpent++;
    if (--vm->fuelBudgetLeft <= 0) {
        return CH_DISPATCH_BUDGET;
    }
    return CH_DISPATCH_OK;
}

static int32_t jit_h_load_str(ChVmState *vm, ChCallFrame *fp, uint32_t strIdx, uint64_t *outVal) {
    ChFuncMeta *fm = &vm->funcs[fp->fnId];
    if (fm->strPool != NULL && strIdx < fm->numStrings && fm->strPool[strIdx] != 0u) {
        *outVal = fm->strPool[strIdx];
        return CH_DISPATCH_OK;
    }
    return ch_slow_load_str(vm, strIdx, outVal);
}

static int32_t jit_h_op_add(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    if (ch_is_number(lhs) && ch_is_number(rhs)) {
        *outVal = ch_box_arith_result(ch_u64_to_f64(lhs) + ch_u64_to_f64(rhs));
        return CH_DISPATCH_OK;
    }
    if (ch_is_string(lhs) && ch_is_string(rhs)) {
        if (ch_concat_str_fast(vm, lhs, rhs, outVal)) {
            return CH_DISPATCH_OK;
        }
    } else if ((ch_is_string(lhs) && ch_is_number(rhs)) || (ch_is_number(lhs) && ch_is_string(rhs))) {
        if (ch_concat_str_int(vm, lhs, rhs, outVal)) {
            return CH_DISPATCH_OK;
        }
    }
    return ch_slow_add(vm, lhs, rhs, outVal);
}

static int32_t jit_h_op_binary(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    double ld = 0.0, rd = 0.0;
    if (ch_is_number(lhs) && ch_is_number(rhs)) {
        ld = ch_u64_to_f64(lhs);
        rd = ch_u64_to_f64(rhs);
    } else if (ch_may_be_bigint(lhs) || ch_may_be_bigint(rhs)) {
        return ch_slow_binary_op(vm, op, lhs, rhs, outVal);
    } else {
        if (ch_is_number(lhs)) {
            ld = ch_u64_to_f64(lhs);
        } else {
            int32_t st = ch_slow_to_number(vm, lhs, &ld);
            if (st != CH_DISPATCH_OK) return st;
        }
        if (ch_is_number(rhs)) {
            rd = ch_u64_to_f64(rhs);
        } else {
            int32_t st = ch_slow_to_number(vm, rhs, &rd);
            if (st != CH_DISPATCH_OK) return st;
        }
    }
    switch (op) {
        case CH_OP_SUB:     *outVal = ch_box_arith_result(ld - rd); break;
        case CH_OP_MUL:     *outVal = ch_box_arith_result(ld * rd); break;
        case CH_OP_DIV:     *outVal = ch_box_arith_result(ld / rd); break;
        case CH_OP_MOD:     *outVal = ch_f64_to_u64(fmod(ld, rd)); break;
        case CH_OP_BIT_AND: *outVal = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ld) & ch_f64_to_i32(rd))); break;
        case CH_OP_BIT_OR:  *outVal = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ld) | ch_f64_to_i32(rd))); break;
        case CH_OP_BIT_XOR: *outVal = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ld) ^ ch_f64_to_i32(rd))); break;
        case CH_OP_SHL:     *outVal = ch_f64_to_u64_nonan((double)(int32_t)((uint32_t)ch_f64_to_i32(ld) << (ch_f64_to_u32(rd) & 31u))); break;
        case CH_OP_SHR:     *outVal = ch_f64_to_u64_nonan((double)(ch_f64_to_i32(ld) >> (ch_f64_to_u32(rd) & 31u))); break;
        case CH_OP_USHR:    *outVal = ch_f64_to_u64_nonan((double)(ch_f64_to_u32(ld) >> (ch_f64_to_u32(rd) & 31u))); break;
        default:            *outVal = CH_ETAG_UNDEFINED; break;
    }
    return CH_DISPATCH_OK;
}

static int32_t jit_h_op_unary_num(ChVmState *vm, uint32_t op, uint64_t val, uint64_t *outVal) {
    double d = 0.0;
    if (ch_is_number(val)) {
        d = ch_u64_to_f64(val);
    } else if (ch_may_be_bigint(val)) {
        return ch_slow_binary_op(vm, op, val, CH_ETAG_UNDEFINED, outVal);
    } else {
        int32_t st = ch_slow_to_number(vm, val, &d);
        if (st != CH_DISPATCH_OK) return st;
    }
    switch (op) {
        case CH_OP_NEG:     *outVal = ch_f64_to_u64(-d); break;
        case CH_OP_INC_REG: *outVal = ch_f64_to_u64(d + 1.0); break;
        case CH_OP_DEC_REG: *outVal = ch_f64_to_u64(d - 1.0); break;
        case CH_OP_BIT_NOT: *outVal = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(d))); break;
        default:            *outVal = CH_ETAG_UNDEFINED; break;
    }
    return CH_DISPATCH_OK;
}

static int32_t jit_h_op_compare(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    int r = -1;
    switch (op) {
        case CH_OP_LT:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = ch_u64_to_f64(lhs) < ch_u64_to_f64(rhs) ? 1 : 0;
            } else {
                r = ch_slow_compare_lt(vm, lhs, rhs);
            }
            break;
        case CH_OP_LE:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = ch_u64_to_f64(lhs) <= ch_u64_to_f64(rhs) ? 1 : 0;
            } else {
                r = ch_slow_compare_le(vm, lhs, rhs);
            }
            break;
        case CH_OP_GT:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = ch_u64_to_f64(lhs) > ch_u64_to_f64(rhs) ? 1 : 0;
            } else {
                r = ch_slow_compare_lt(vm, rhs, lhs);
            }
            break;
        case CH_OP_GE:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = ch_u64_to_f64(lhs) >= ch_u64_to_f64(rhs) ? 1 : 0;
            } else {
                r = ch_slow_compare_le(vm, rhs, lhs);
            }
            break;
        case CH_OP_EQ:
            r = ch_loose_eq_fast(vm->cageBase, lhs, rhs);
            if (r < 0) r = ch_slow_abstract_eq(vm, lhs, rhs);
            break;
        case CH_OP_NEQ:
            r = ch_loose_eq_fast(vm->cageBase, lhs, rhs);
            if (r < 0) r = ch_slow_abstract_eq(vm, lhs, rhs);
            if (r >= 0) r = !r;
            break;
        case CH_OP_STRICT_EQ:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = (ch_u64_to_f64(lhs) == ch_u64_to_f64(rhs)) ? 1 : 0;
            } else if (ch_is_string(lhs) && ch_is_string(rhs)) {
                r = ch_str_eq_fast(vm->cageBase, lhs, rhs);
            } else if (ch_may_be_bigint(lhs) && ch_may_be_bigint(rhs)) {
                r = vm->ops.strictEq(vm, lhs, rhs);
            } else {
                r = (lhs == rhs) ? 1 : 0;
            }
            break;
        case CH_OP_STRICT_NEQ:
            if (ch_is_number(lhs) && ch_is_number(rhs)) {
                r = (ch_u64_to_f64(lhs) != ch_u64_to_f64(rhs)) ? 1 : 0;
            } else if (ch_is_string(lhs) && ch_is_string(rhs)) {
                r = !ch_str_eq_fast(vm->cageBase, lhs, rhs);
            } else if (ch_may_be_bigint(lhs) && ch_may_be_bigint(rhs)) {
                r = vm->ops.strictEq(vm, lhs, rhs);
                if (r >= 0) r = !r;
            } else {
                r = (lhs != rhs) ? 1 : 0;
            }
            break;
        default:
            r = 0;
            break;
    }
    if (__builtin_expect(r < 0, 0)) return CH_DISPATCH_THROW;
    *outVal = r ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return CH_DISPATCH_OK;
}

static int32_t jit_h_to_bool(ChVmState *vm, uint64_t val) {
    return ch_inline_truthy_cage(vm->cageBase, val);
}

static int32_t jit_h_new_object(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal) {
    if (ch_new_object_fast(vm, inlineCap, outVal)) return CH_DISPATCH_OK;
    return ch_slow_new_object(vm, inlineCap, outVal);
}

static int32_t jit_h_new_array(ChVmState *vm, uint32_t len, uint32_t elemKind, uint64_t *outVal) {
    if (ch_new_array_fast(vm, len, elemKind, outVal)) return CH_DISPATCH_OK;
    return ch_slow_new_array(vm, len, elemKind, outVal);
}

static int32_t jit_h_new_obj_buf(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal) {
    if (ch_new_obj_buf_fast(vm, &vm->funcs[fp->fnId], tplIdx, outVal)) return CH_DISPATCH_OK;
    vm->fp = fp;
    return ch_slow_new_obj_buf(vm, tplIdx, outVal);
}

static int32_t jit_h_new_arr_buf(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal) {
    if (ch_new_arr_buf_fast(vm, &vm->funcs[fp->fnId], tplIdx, outVal)) return CH_DISPATCH_OK;
    vm->fp = fp;
    return ch_slow_new_arr_buf(vm, tplIdx, outVal);
}

static uint32_t jit_h_switch_int(uint64_t val, int32_t minVal, uint32_t range) {
    return ch_switch_int_slot(val, minVal, range);
}

// @ref LLP 0002#jit-helper-arguments -- root discVal across loadStr slow path which can trigger GC
static int32_t jit_h_switch_str(
    ChVmState *vm, ChCallFrame *fp, uint64_t discVal,
    const uint32_t *payload, uint32_t log2Sz, uint32_t *outSlot
) {
    while (1) {
        ChFuncMeta *fm = &vm->funcs[fp->fnId];
        uint32_t needIdx = 0;
        int32_t slot = ch_switch_str_probe(vm->cageBase, fm->strPool, fm->numStrings, discVal, payload, log2Sz, &needIdx);
        if (__builtin_expect(slot >= 0, 1)) {
            *outSlot = (uint32_t)slot;
            return CH_DISPATCH_OK;
        }
        uint64_t tmp = CH_ETAG_UNDEFINED;
        ChRootBlock block = { vm->cRootChain, &discVal, 1u, 0 };
        vm->cRootChain = &block;
        int32_t st = ch_slow_load_str(vm, needIdx, &tmp);
        vm->cRootChain = block.prev;
        if (st != CH_DISPATCH_OK) return st;
    }
}

static int32_t jit_h_get_prop(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    uint32_t accFn = 0;
    int hit = ch_aot_get_prop_mega(vm, &vm->funcs[fp->fnId], vm->cageBase, vm->picEpoch, obj, atomId, ic, outVal, &accFn);
    if (__builtin_expect(hit == 1, 1)) return CH_DISPATCH_OK;
    return vm->aotHelpers->getPropSlow(vm, fp, hit, obj, atomId, ic, accFn, outVal);
}

static int32_t jit_h_set_prop(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t rawAtom, uint64_t val, ChPic4 *ic) {
    uint32_t accFn = 0;
    int hit = ch_aot_set_prop(vm, vm->picEpoch, obj, val, ic, &accFn);
    if (__builtin_expect(hit == 1, 1)) return CH_DISPATCH_OK;
    return vm->aotHelpers->setPropSlow(vm, fp, hit, obj, rawAtom, val, ic, accFn);
}

static int32_t jit_h_get_elem(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t *outVal) {
    if (ch_aot_get_elem(vm, vm->cageBase, obj, key, outVal)) return CH_DISPATCH_OK;
    return ch_slow_get_elem(vm, obj, key, outVal);
}

static int32_t jit_h_set_elem(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t val) {
    if (ch_aot_set_elem(vm, obj, key, val)) return CH_DISPATCH_OK;
    return vm->aotSetElemSlow
        ? vm->aotSetElemSlow(vm, fp, obj, key, val)
        : ch_slow_set_elem(vm, obj, key, val);
}

static int32_t jit_h_get_length(ChVmState *vm, uint64_t obj, uint64_t *outVal) {
    if (ch_aot_get_length(vm, vm->cageBase, obj, outVal)) return CH_DISPATCH_OK;
    return ch_slow_get_length(vm, obj, outVal);
}

static int32_t jit_h_array_push(ChVmState *vm, uint64_t arr, uint64_t val) {
    if (ch_array_push_fast(vm, arr, val)) return CH_DISPATCH_OK;
    return ch_slow_array_push(vm, arr, val);
}

static int32_t jit_h_new_closure(ChVmState *vm, ChCallFrame *fp, uint32_t bx, uint64_t *outVal) {
    uint32_t gfn = vm->funcs[fp->fnId].closureBase + bx;
    if (ch_new_closure_fast(vm, gfn, outVal)) return CH_DISPATCH_OK;
    return ch_slow_new_closure(vm, gfn, outVal);
}

/* Boxes a double through the slow path, which can run a moving GC. `*container` is a root while the
 * slow path runs, so that the caller reads the address of the cell from it after the call. */
// @ref LLP 0002#jit-helper-arguments -- a helper argument is a copy that the GC does not update
static int32_t jit_box_double_rooted(ChVmState *vm, double num, uint32_t *outSv, uint64_t *container) {
    ChRootBlock block = { vm->cRootChain, container, 1u, 0 };
    vm->cRootChain = &block;
    int32_t st = ch_slow_box_double(vm, num, outSv);
    vm->cRootChain = block.prev;
    return st;
}

static int32_t jit_h_set_cl_upval(ChVmState *vm, uint64_t clVal, uint32_t idx, uint64_t val) {
    uint32_t sv = 0;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        int32_t st = jit_box_double_rooted(vm, ch_u64_to_f64(val), &sv, &clVal);
        if (st != CH_DISPATCH_OK) return st;
    }
    uint32_t off = ch_as_ptr(clVal);
    memcpy(vm->cageBase + off + sizeof(ChClosureCell) + (size_t)idx * 4u, &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    return CH_DISPATCH_OK;
}

static int32_t jit_h_new_cell(ChVmState *vm, uint64_t initVal, uint64_t *outVal) {
    if (ch_new_cell_fast(vm, initVal, outVal)) return CH_DISPATCH_OK;
    return ch_slow_new_cell(vm, initVal, outVal);
}

static int32_t jit_h_store_cell(ChVmState *vm, uint64_t cellVal, uint64_t val, uint32_t checkTdz) {
    if (checkTdz) {
        uint32_t prev = 0;
        memcpy(&prev, vm->cageBase + ch_as_ptr(cellVal) + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prev == CH_SV_EMPTY, 0)) {
            uint64_t dummy = CH_ETAG_UNDEFINED;
            return ch_slow_get_global(vm, 0xffffffffu, NULL, &dummy);
        }
    }
    uint32_t sv = 0;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        int32_t st = jit_box_double_rooted(vm, ch_u64_to_f64(val), &sv, &cellVal);
        if (st != CH_DISPATCH_OK) return st;
    }
    uint32_t off = ch_as_ptr(cellVal);
    memcpy(vm->cageBase + off + offsetof(ChUpvalCell, slot), &sv, 4);
    ch_check_write_barrier(vm, off, sv);
    return CH_DISPATCH_OK;
}

static int32_t jit_h_tdz_throw(ChVmState *vm) {
    uint64_t dummy = CH_ETAG_UNDEFINED;
    return ch_slow_get_global(vm, 0xffffffffu, NULL, &dummy);
}

static int32_t jit_h_get_global(ChVmState *vm, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    if (ch_aot_get_global(vm, vm->cageBase, vm->picEpoch, vm->globalObj, vm->globalLexEnv, ic, outVal)) {
        return CH_DISPATCH_OK;
    }
    return ch_slow_get_global(vm, atomId, ic, outVal);
}

static int32_t jit_h_set_global(ChVmState *vm, uint32_t atomId, uint64_t val, ChPic4 *ic) {
    if (ch_aot_set_global(vm, vm->picEpoch, val, ic)) return CH_DISPATCH_OK;
    return ch_slow_set_global(vm, atomId, val, ic);
}

static int32_t jit_h_call(
    ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
    uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet
) {
    const int discard = ((argc >> 31) != 0u) && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u && fp->tryDepth == 0u;
    const uint32_t rawArgc = argc & 0x7FFFFFFFu;
    if (ch_is_object(callee)) {
        const uint32_t cOff = ch_as_ptr(callee);
        if (cOff != 0u) {
            ChCellHeader ch;
            memcpy(&ch, vm->cageBase + cOff, sizeof(ch));
            if (ch.kind == CH_CELL_NATIVE_FN && (ch.flags & CH_FLAG_JSI_HOST_FN) == 0u) {
                switch (ch.aux) {
                case CH_NATIVE_FAST_REGEXP_LITERAL:
                    if (rawArgc == 2u && ch_aot_regexp_literal_fast(vm, args[0], args[1], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_REGEXP_TEST:
                    if (rawArgc >= 1u && ch_aot_regexp_test_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_REGEXP_EXEC:
                    if (rawArgc >= 1u && ch_aot_regexp_exec_fast(vm, thisVal, args[0], discard, outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_STR_REPLACE:
                    if (rawArgc >= 2u && ch_aot_str_replace_fast(vm, thisVal, args[0], args[1], discard, outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_INDEX_OF:
                    if (rawArgc == 1u && ch_aot_array_index_of_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_INCLUDES:
                    if (rawArgc == 1u && ch_aot_array_includes_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_PUSH:
                    if (rawArgc == 1u && ch_try_array_push_1_fast(vm, vm->cageBase, callee, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_REQUIRE_OBJ:
                    if (rawArgc >= 1u && args[0] != CH_ETAG_NULL && args[0] != CH_ETAG_UNDEFINED) {
                        *outRet = args[0];
                        return CH_DISPATCH_OK;
                    }
                    break;
                case CH_NATIVE_FAST_TO_NUMERIC:
                    if (rawArgc >= 1u) {
                        double n = 0.0;
                        if (ch_try_prim_to_number(args[0], &n)) {
                            *outRet = ch_f64_to_u64(n);
                            return CH_DISPATCH_OK;
                        }
                    }
                    break;
                case CH_NATIVE_FAST_OBJ_REST:
                    if (rawArgc == 2u && ch_obj_rest_fast(vm, args[0], args[1], outRet)) return CH_DISPATCH_OK;
                    break;
                default:
                    break;
                }
            }
        }
    }
    return vm->aotHelpers->callGeneric(vm, fp, nregs, callee, thisVal, args, rawArgc, outRet);
}

static int32_t jit_h_call_method(
    ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
    uint64_t thisVal, uint32_t atomId, ChPic4 *ic, const uint64_t *args, uint32_t argc, uint64_t *outRet
) {
    const int discard = ((atomId >> 31) != 0u) && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u && fp->tryDepth == 0u;
    const uint32_t rawAtom = atomId & 0x7FFFFFFFu;
    uint64_t callee = CH_ETAG_UNDEFINED;
    uint32_t accFn = 0;
    int hit = 0;
    if (ch_is_string(thisVal) && ic != NULL) {
        const ChPicEntry *e0 = &ic->entries[0];
        if (__builtin_expect(e0->kindEpoch == ((vm->picEpoch << 8) | CH_PIC_STRING_PROTO_INLINE), 1)) {
            const uint32_t sp = vm->stringProto;
            if (__builtin_expect(sp != 0u && sp == e0->aux, 1)) {
                const uint8_t *cage = vm->cageBase;
                ChObjectCell ho;
                memcpy(&ho, cage + sp, sizeof(ho));
                if (__builtin_expect(ho.header.kind == CH_CELL_OBJECT && ho.header.extra == e0->shapeId, 1)) {
                    const uint32_t slot = e0->slot;
                    uint32_t sv = CH_SV_EMPTY;
                    if (slot < ho.header.aux) {
                        memcpy(&sv, cage + sp + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
                    } else if (ho.overflow != 0u) {
                        const uint32_t oi = slot - ho.header.aux;
                        uint32_t olen = 0u;
                        memcpy(&olen, cage + ho.overflow + offsetof(ChSmallValueArrayCell, len), 4);
                        if (oi < olen) {
                            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                        }
                    }
                    if (sv != CH_SV_EMPTY) {
                        int isAcc = 0;
                        if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0u) {
                            ChCellHeader vh;
                            memcpy(&vh, cage + (sv & ~7u), sizeof(vh));
                            if (vh.kind == CH_CELL_ACCESSOR) isAcc = 1;
                        }
                        if (!isAcc) {
                            callee = ch_aot_unpack_sv(cage, sv);
                            hit = 1;
                        }
                    }
                }
            }
        }
    }
    if (!hit) {
        hit = ch_aot_get_method_mega(vm, &vm->funcs[fp->fnId], vm->cageBase, vm->picEpoch, thisVal, rawAtom, ic, &callee, &accFn);
    }
    if (__builtin_expect(hit != 1, 0)) {
        /* The slow lookup can run a getter or a proxy trap, and thus a GC that moves the receiver. */
        // @ref LLP 0002#jit-helper-arguments -- a helper argument is a copy that the GC does not update
        ChRootBlock block = { vm->cRootChain, &thisVal, 1u, 0 };
        vm->cRootChain = &block;
        int32_t st = vm->aotHelpers->getPropSlow(vm, fp, hit, thisVal, rawAtom, ic, accFn, &callee);
        vm->cRootChain = block.prev;
        if (st != CH_DISPATCH_OK) return st;
    }
    if (ch_is_object(callee)) {
        const uint32_t cOff = ch_as_ptr(callee);
        if (cOff != 0u) {
            ChCellHeader ch;
            memcpy(&ch, vm->cageBase + cOff, sizeof(ch));
            if (ch.kind == CH_CELL_NATIVE_FN && (ch.flags & CH_FLAG_JSI_HOST_FN) == 0u) {
                switch (ch.aux) {
                case CH_NATIVE_FAST_REGEXP_TEST:
                    if (argc >= 1u && ch_aot_regexp_test_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_REGEXP_EXEC:
                    if (argc >= 1u && ch_aot_regexp_exec_fast(vm, thisVal, args[0], discard, outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_STR_REPLACE:
                    if (argc >= 2u && ch_aot_str_replace_fast(vm, thisVal, args[0], args[1], discard, outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_INDEX_OF:
                    if (argc == 1u && ch_aot_array_index_of_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_INCLUDES:
                    if (argc == 1u && ch_aot_array_includes_fast(vm, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                case CH_NATIVE_FAST_ARRAY_PUSH:
                    if (argc == 1u && ch_try_array_push_1_fast(vm, vm->cageBase, callee, thisVal, args[0], outRet)) return CH_DISPATCH_OK;
                    break;
                default:
                    break;
                }
            }
        }
    }
    return vm->aotHelpers->callGeneric(vm, fp, nregs, callee, thisVal, args, argc, outRet);
}

static int32_t jit_h_construct(
    ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
    uint64_t ctor, const uint64_t *args, uint32_t argc, uint64_t *outRet
) {
    return vm->aotHelpers->constructGeneric(vm, fp, nregs, ctor, args, argc, outRet);
}

static uint64_t jit_h_typeof(ChVmState *vm, uint64_t val) {
    return ch_typeof_fast(vm, vm->cageBase, val);
}

static int32_t jit_h_load_this_sloppy(ChVmState *vm, ChCallFrame *fp, uint64_t *outVal) {
    uint64_t tv = fp->thisVal;
    if (tv == CH_ETAG_UNDEFINED || tv == CH_ETAG_NULL) {
        *outVal = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
        return CH_DISPATCH_OK;
    }
    if (ch_is_object(tv) || ch_is_closure(tv)) {
        *outVal = tv;
        return CH_DISPATCH_OK;
    }
    uint64_t boxed = CH_ETAG_UNDEFINED;
    int32_t st = ch_slow_box_this(vm, tv, &boxed);
    if (st != CH_DISPATCH_OK) return st;
    fp->thisVal = boxed;
    *outVal = boxed;
    return CH_DISPATCH_OK;
}

static int32_t jit_h_instanceof(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal) {
    int io = ch_aot_instanceof_inline(vm, vm->cageBase, lhs, rhs);
    if (__builtin_expect(io < 0, 0)) {
        io = ch_slow_instance_of(vm, lhs, rhs);
        if (io < 0) return CH_DISPATCH_THROW;
    }
    *outVal = io ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return CH_DISPATCH_OK;
}

static int32_t jit_h_set_proto(ChVmState *vm, uint64_t obj, uint64_t proto) {
    return ch_slow_set_proto(vm, obj, proto);
}

static int32_t jit_h_super_init(ChVmState *vm, uint64_t inst, uint64_t targetCtor, uint64_t *outVal) {
    if (ch_super_init_fast(vm->cageBase, inst, targetCtor)) {
        *outVal = inst;
        return CH_DISPATCH_OK;
    }
    return ch_slow_super_init(vm, inst, targetCtor, outVal);
}

static int32_t jit_h_load_arguments(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal) {
    return ch_slow_new_arguments(vm, fp, restStart, outVal);
}

static uint64_t jit_h_unpack_sv(const uint8_t *cage, uint32_t sv) {
    return ch_aot_unpack_sv(cage, sv);
}

static int32_t jit_h_regexp_test(ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal) {
    return ch_aot_regexp_test_fast(vm, thisVal, arg0, outVal);
}

static int32_t jit_h_regexp_exec(
    ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint32_t dstIsDead, uint64_t *outVal
) {
    const int discard = (dstIsDead != 0u) && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u && fp->tryDepth == 0u;
    return ch_aot_regexp_exec_fast(vm, thisVal, arg0, discard, outVal);
}

static int32_t jit_h_str_replace(
    ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint64_t arg1, uint32_t dstIsDead, uint64_t *outVal
) {
    const int discard = (dstIsDead != 0u) && (vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u && fp->tryDepth == 0u;
    return ch_aot_str_replace_fast(vm, thisVal, arg0, arg1, discard, outVal);
}

static const ChJitHelpers g_jit_helpers = {
    .dispatchInterpreted = jit_h_dispatch_interp,
    .fuelTick            = jit_h_fuel_tick,
    .loadStr             = jit_h_load_str,
    .opAdd               = jit_h_op_add,
    .opBinary            = jit_h_op_binary,
    .opUnaryNum          = jit_h_op_unary_num,
    .opCompare           = jit_h_op_compare,
    .toBool              = jit_h_to_bool,
    .newObject           = jit_h_new_object,
    .newArray            = jit_h_new_array,
    .newObjBuf           = jit_h_new_obj_buf,
    .newArrBuf           = jit_h_new_arr_buf,
    .switchInt           = jit_h_switch_int,
    .switchStr           = jit_h_switch_str,
    .getProp             = jit_h_get_prop,
    .setProp             = jit_h_set_prop,
    .getElem             = jit_h_get_elem,
    .setElem             = jit_h_set_elem,
    .getLength           = jit_h_get_length,
    .arrayPush           = jit_h_array_push,
    .newClosure          = jit_h_new_closure,
    .setClUpval          = jit_h_set_cl_upval,
    .newCell             = jit_h_new_cell,
    .storeCell           = jit_h_store_cell,
    .tdzThrow            = jit_h_tdz_throw,
    .getGlobal           = jit_h_get_global,
    .setGlobal           = jit_h_set_global,
    .call                = jit_h_call,
    .callMethod          = jit_h_call_method,
    .construct           = jit_h_construct,
    .typeOf              = jit_h_typeof,
    .loadThisSloppy      = jit_h_load_this_sloppy,
    .instanceOf          = jit_h_instanceof,
    .setProto            = jit_h_set_proto,
    .superInit           = jit_h_super_init,
    .loadArguments       = jit_h_load_arguments,
    .unpackSv            = jit_h_unpack_sv,
    .regexpTest          = jit_h_regexp_test,
    .regexpExec          = jit_h_regexp_exec,
    .strReplace          = jit_h_str_replace,
};

/* -------------------------------------------------------------------------
 * ARM64 Assembler & Two-Stream Buffer (mainBuf + coldBuf)
 * ------------------------------------------------------------------------- */

enum {
    A64_EQ = 0, A64_NE = 1, A64_HS = 2, A64_LO = 3,
    A64_MI = 4, A64_PL = 5, A64_VS = 6, A64_VC = 7,
    A64_HI = 8, A64_LS = 9, A64_GE = 10, A64_LT = 11,
    A64_GT = 12, A64_LE = 13
};

/* Pinned registers:
 *   VM-global across ALL JIT functions (never touched by fastEntry!):
 *     x19 = vm, x23 = cage, x26 = CH_FIRST_TAG_BITS, x27 = &g_jit_helpers, x28 = CH_ETAG_UNDEFINED
 *   Per-function in fastEntry:
 *     x20 = fp, x22 = fp->regs, x25 = consts (only saved/loaded if usesConsts)
 *     x21, x24, d8..d15 = loop-promoted regs/arrays (only saved if hasLoopOpt)
 */
enum {
    R_VM      = 19,
    R_FP      = 20,
    R_ARR1    = 21, /* outRet in public wrapper; hoisted arr1 dataPtr inside promoted loop */
    R_REGS    = 22,
    R_CAGE    = 23,
    R_ARR0    = 24, /* hoisted arr0 dataPtr inside promoted loop */
    R_CONSTS  = 25,
    R_TAGBASE = 26,
    R_HELPERS = 27,
    R_UNDEF   = 28,
    R_FP29    = 29,
    R_LR      = 30,
    R_SP      = 31,
    R_ZR      = 31,
};

typedef struct {
    uint32_t *words;
    uint32_t len;
    uint32_t cap;
    int oom;
    uint8_t zeroX21OnHelper; /* when 1, e_call_helper emits `mov x21, xzr` after blr for GC-safe BB obj cache */
} JitBuf;

static void jb_init(JitBuf *b, uint32_t cap) {
    b->words = (uint32_t *)malloc((size_t)cap * 4u);
    b->len = 0;
    b->cap = b->words ? cap : 0;
    b->oom = b->words ? 0 : 1;
    b->zeroX21OnHelper = 0u;
}

static void jb_free(JitBuf *b) {
    free(b->words);
    b->words = NULL;
    b->len = 0;
    b->cap = 0;
}

static inline uint32_t jb_emit(JitBuf *b, uint32_t insn) {
    if (__builtin_expect(b->oom, 0)) return 0;
    if (__builtin_expect(b->len >= b->cap, 0)) {
        uint32_t ncap = b->cap ? b->cap * 2u : 256u;
        uint32_t *nw = (uint32_t *)realloc(b->words, (size_t)ncap * 4u);
        if (!nw) { b->oom = 1; return 0; }
        b->words = nw;
        b->cap = ncap;
    }
    uint32_t idx = b->len++;
    b->words[idx] = insn;
    return idx;
}

enum {
    FIX_B26  = 0,
    FIX_BC19 = 1,
};

enum {
    TGT_PC        = 0, /* targetId = bytecode pc (preheader if loop header!) */
    TGT_COLD      = 1, /* targetId = word index in coldBuf */
    TGT_MAIN      = 2, /* targetId = word index in mainBuf */
    TGT_RET_EPIL  = 3, /* fastEntry epilogue (w0 = status, x1 = retVal) */
    TGT_UNWIND    = 4, /* exception throw/catch unwind stub in coldBuf */
};

typedef struct {
    uint32_t srcStream; /* 0 = main, 1 = cold */
    uint32_t srcIdx;
    uint32_t targetKind;
    uint32_t targetId;
    uint8_t  fixKind;
} JitFixup;

/* Promoted inner numeric loop descriptor */
#define JIT_MAX_PROMO_REGS   30u
#define JIT_MAX_INT_PROMO    26u
#define JIT_INT_FP_TAG       0x40u /* Tier A: raw int64 in FP reg; Tier B: int64 in GP reg */
#define JIT_MAX_HOIST_ARRS   4u
#define JIT_MAX_HOIST_UPVALS 4u
#define JIT_MAX_LOOPS        16u

enum {
    JIT_AKIND_PACKED_DOUBLE = 0,
    JIT_AKIND_UINT8         = 1,
    JIT_AKIND_INT32         = 2,
    JIT_AKIND_FLOAT64       = 3,
    JIT_AKIND_PACKED_SV     = 4,
};

/* 26 caller-saved registers for promoted int64_t scalars in Tier A loops:
 * first 10 in GP regs (x2..x8, x11..x13), next 16 raw 64-bit ints in FP regs (d2..d7, d16..d25). */
static const uint8_t kJitIntPromoRegs[JIT_MAX_INT_PROMO] = {
    2, 3, 4, 5, 6, 7, 8, 11, 12, 13,
    0x42, 0x43, 0x44, 0x45, 0x46, 0x47,
    0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59
};

/* 21 caller-saved FP registers used for promoted double scalars in Tier B loops (ZERO callee saves!) */
static const uint8_t kJitDblPromoRegs[21] = {
    3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
};

/* Free caller-saved GP registers available for integer indices/counters in Dual-Domain Tier B
 * (all 4 array kinds are packed into w16, freeing w12/w13/w6 completely!). */
static const uint8_t kJitTbGpArr2[9] = { 2, 3, 4, 5, 6, 7, 8, 12, 13 };
static const uint8_t kJitTbGpArr3[7] = { 2, 3, 6, 7, 8, 12, 13 };
static const uint8_t kJitTbGpArr4[5] = { 2, 3, 6, 12, 13 };

static inline int jit_tb_is_int_hw(int8_t hw) {
    return hw >= 0 && (((uint8_t)hw & JIT_INT_FP_TAG) != 0u);
}
static inline uint32_t jit_tb_gp(int8_t hw) {
    return (uint32_t)((uint8_t)hw & 31u);
}
static inline int jit_is_exact_int_const(const ChFuncMeta *fm, uint32_t bx, int64_t *outVal) {
    if (fm->consts == NULL) return 0;
    double cd = fm->consts[bx];
    uint64_t cb = 0; memcpy(&cb, &cd, 8);
    if (cb == UINT64_C(0x8000000000000000)) return 0;
    if (!(cd >= -4503599627370495.0 && cd <= 4503599627370495.0)) return 0;
    int64_t iv = (int64_t)cd;
    if ((double)iv != cd) return 0;
    if (outVal) *outVal = iv;
    return 1;
}

typedef struct {
    uint8_t upvalIdx;
    uint8_t isCell; /* 1 = GET_UPVAL + LOAD_CELL, 0 = direct GET_UPVAL */
    uint8_t hwReg;  /* GP reg (Tier A) or FP d-reg (Tier B) */
} JitHoistUpval;

typedef struct {
    uint32_t hdrPc;
    uint32_t backPc;
    uint8_t  isIntLoop;      /* 1 = Tier A int64_t loop, 0 = Tier B double loop */
    uint8_t  usesGetLength;  /* 1 if loop contains GET_LENGTH */
    uint32_t numPromo;
    uint8_t  promoRegs[JIT_MAX_PROMO_REGS];
    uint8_t  promoLiveIn[JIT_MAX_PROMO_REGS];
    uint8_t  promoDirty[JIT_MAX_PROMO_REGS];
    int8_t   regToD[256]; /* -1 or hw reg (kJitIntPromoRegs or kJitDblPromoRegs) */
    uint32_t numArrs;
    uint8_t  arrRegs[JIT_MAX_HOIST_ARRS];
    uint8_t  arrWritten[JIT_MAX_HOIST_ARRS];
    int8_t   regToArr[256]; /* -1 or 0..3 */
    uint32_t numUpvals;
    JitHoistUpval upvals[JIT_MAX_HOIST_UPVALS];
} JitLoopInfo;

typedef struct {
    JitBuf mainB;
    JitBuf coldB;
    JitFixup *fixups;
    uint32_t fixLen;
    uint32_t fixCap;
    uint32_t *pcOff;
    uint32_t retEpilColdIdx;
    uint32_t unwindColdIdx;
    uint32_t codeLen;
    uint32_t numRegs;
    uint32_t frameBytes;
    uint32_t scratch0Off;
    uint32_t arrStackOff; /* stack offset for arr2/arr3 (32 bytes) when hasDoubleLoop */
    uint32_t inlineBaseOff; /* stack offset for inlined leaf slice(s) (160 or 320 bytes) */
    uint32_t curFnId;
    int usesConsts;
    int hasIntLoop;
    int hasDoubleLoop;
    int hasLoopOpt;
    int hasBbObjCache;
    int hasInlineLeaf;
    int hasNestedInlineLeaf;
    int hasTry;
    int fail;
    /* Per-basic-block known-number bitset (256 regs) */
    uint64_t knownNum[4];
    /* Intra-BB object/shape/this cache in x21 (ChObjectCell* or 0=invalidated) and w24 (shapeId) */
    uint64_t bbObjMask[4];
    uint64_t bbRegIsThis[4];
    int bbObjIsThis;
    /* Per-basic-block GET_GLOBAL IC provenance for static method inlining (e.g. Strength.stronger) */
    int32_t regGlobalIc[256];
    /* Compile-time speculative SmallValue provenance (GET_GLOBAL + GET_PROP chains, always runtime-guarded!) */
    uint8_t regPeekValid[256];
    uint32_t regPeekSv[256];
    /* Single-use unmapped `arguments` forwarding to `fn.apply(thisArg, arguments)` */
    int lazyArgsActive;
    uint8_t lazyArgsReg;
    uint32_t lazyArgsDefPc;
    uint32_t lazyArgsMovePc;
    uint32_t lazyArgsCallPc;
    /* Virtual read-only unmapped `arguments` (arguments.length + arguments[i], zero heap alloc!) */
    int virtArgsActive;
    uint8_t virtArgsReg;
    uint32_t virtArgsDefPc;
    uint64_t virtArgsMask[4];
} JitCtx;

static inline int va_has(const JitCtx *c, uint32_t r) {
    return (int)((c->virtArgsMask[r >> 6] >> (r & 63u)) & 1u);
}
static inline void va_set(JitCtx *c, uint32_t r) {
    c->virtArgsMask[r >> 6] |= (UINT64_C(1) << (r & 63u));
}

static inline void reg_global_clear_all(JitCtx *c) {
    for (uint32_t i = 0; i < 256u; i++) c->regGlobalIc[i] = -1;
}
static inline void reg_peek_clear_all(JitCtx *c) {
    memset(c->regPeekValid, 0, sizeof(c->regPeekValid));
}
static inline void bb_obj_clear(JitCtx *c) {
    c->bbObjMask[0] = c->bbObjMask[1] = c->bbObjMask[2] = c->bbObjMask[3] = 0;
    c->bbObjIsThis = 0;
}
static inline void bb_clear_all(JitCtx *c) {
    bb_obj_clear(c);
    c->bbRegIsThis[0] = c->bbRegIsThis[1] = c->bbRegIsThis[2] = c->bbRegIsThis[3] = 0;
}
static inline void bb_kill_reg(JitCtx *c, uint32_t r) {
    uint64_t bit = UINT64_C(1) << (r & 63u);
    c->bbObjMask[r >> 6] &= ~bit;
    c->bbRegIsThis[r >> 6] &= ~bit;
}
static inline int bb_is_this(const JitCtx *c, uint32_t r) {
    return (int)((c->bbRegIsThis[r >> 6] >> (r & 63u)) & 1u);
}
static inline void bb_set_this(JitCtx *c, uint32_t r) {
    c->bbRegIsThis[r >> 6] |= (UINT64_C(1) << (r & 63u));
}
static inline int bb_is_cached(const JitCtx *c, uint32_t r) {
    if (!c->hasBbObjCache) return 0;
    if (((c->bbObjMask[r >> 6] >> (r & 63u)) & 1u) != 0u) return 1;
    if (c->bbObjIsThis && ((c->bbRegIsThis[r >> 6] >> (r & 63u)) & 1u) != 0u) return 1;
    return 0;
}
static inline void bb_set_obj(JitCtx *c, uint32_t r) {
    c->bbObjMask[0] = c->bbObjMask[1] = c->bbObjMask[2] = c->bbObjMask[3] = 0;
    c->bbObjMask[r >> 6] |= (UINT64_C(1) << (r & 63u));
    c->bbObjIsThis = bb_is_this(c, r);
}
static inline void bb_move_reg(JitCtx *c, uint32_t dst, uint32_t src) {
    uint64_t dBit = UINT64_C(1) << (dst & 63u);
    if (((c->bbObjMask[src >> 6] >> (src & 63u)) & 1u) != 0u) c->bbObjMask[dst >> 6] |= dBit;
    else c->bbObjMask[dst >> 6] &= ~dBit;
    if (((c->bbRegIsThis[src >> 6] >> (src & 63u)) & 1u) != 0u) c->bbRegIsThis[dst >> 6] |= dBit;
    else c->bbRegIsThis[dst >> 6] &= ~dBit;
}

static inline void kn_clear_all(JitCtx *c) {
    c->knownNum[0] = c->knownNum[1] = c->knownNum[2] = c->knownNum[3] = 0;
}
static inline int kn_get(const JitCtx *c, uint32_t r) {
    return (int)((c->knownNum[r >> 6] >> (r & 63u)) & 1u);
}
static inline void kn_set(JitCtx *c, uint32_t r) {
    c->knownNum[r >> 6] |= (UINT64_C(1) << (r & 63u));
}
static inline void kn_clr(JitCtx *c, uint32_t r) {
    c->knownNum[r >> 6] &= ~(UINT64_C(1) << (r & 63u));
}

static void jc_add_fixup(JitCtx *c, uint32_t srcStream, uint32_t srcIdx, uint8_t fixKind, uint32_t targetKind, uint32_t targetId) {
    if (c->fail) return;
    if (c->fixLen >= c->fixCap) {
        uint32_t ncap = c->fixCap ? c->fixCap * 2u : 128u;
        JitFixup *nf = (JitFixup *)realloc(c->fixups, (size_t)ncap * sizeof(JitFixup));
        if (!nf) { c->fail = 1; return; }
        c->fixups = nf;
        c->fixCap = ncap;
    }
    c->fixups[c->fixLen++] = (JitFixup){ srcStream, srcIdx, targetKind, targetId, fixKind };
}

/* --- ARM64 instruction emitters --- */

static inline void e_nop(JitBuf *b) { jb_emit(b, 0xD503201Fu); }
static inline void e_movz64(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0xD2800000u | ((hw & 3u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movk64(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0xF2800000u | ((hw & 3u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movz32(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0x52800000u | ((hw & 1u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movk32(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0x72800000u | ((hw & 1u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static void e_imm64(JitBuf *b, uint32_t rd, uint64_t v) {
    uint16_t p0 = (uint16_t)(v & 0xFFFFu);
    uint16_t p1 = (uint16_t)((v >> 16) & 0xFFFFu);
    uint16_t p2 = (uint16_t)((v >> 32) & 0xFFFFu);
    uint16_t p3 = (uint16_t)((v >> 48) & 0xFFFFu);
    int emitted = 0;
    if (p0) { e_movz64(b, rd, p0, 0); emitted = 1; }
    if (p1) { if (emitted) e_movk64(b, rd, p1, 1); else { e_movz64(b, rd, p1, 1); emitted = 1; } }
    if (p2) { if (emitted) e_movk64(b, rd, p2, 2); else { e_movz64(b, rd, p2, 2); emitted = 1; } }
    if (p3) { if (emitted) e_movk64(b, rd, p3, 3); else { e_movz64(b, rd, p3, 3); emitted = 1; } }
    if (!emitted) e_movz64(b, rd, 0, 0);
}
static void e_imm32(JitBuf *b, uint32_t rd, uint32_t v) {
    uint16_t lo = (uint16_t)(v & 0xFFFFu);
    uint16_t hi = (uint16_t)(v >> 16);
    if (lo || !hi) {
        e_movz32(b, rd, lo, 0);
        if (hi) e_movk32(b, rd, hi, 1);
    } else {
        e_movz32(b, rd, hi, 1);
    }
}

static inline void e_mov64(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0xAA0003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_mov32(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0x2A0003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_add64_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x91000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub64_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0xD1000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add32_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x11000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub32_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x51000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xCB000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_lsl1(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000400u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_uxtw(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t sh) {
    jb_emit(b, 0x8B204000u | ((rm & 31u) << 16) | ((sh & 7u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_madd64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t ra) {
    jb_emit(b, 0x9B000000u | ((rm & 31u) << 16) | ((ra & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mul32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1B007C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mul64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x9B007C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_smulh(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x9B407C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_cmp64(JitBuf *b, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xEB00001Fu | ((rm & 31u) << 16) | ((rn & 31u) << 5));
}
static inline void e_cmp32(JitBuf *b, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x6B00001Fu | ((rm & 31u) << 16) | ((rn & 31u) << 5));
}
static inline void e_cmp32_imm(JitBuf *b, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x7100001Fu | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5));
}
static inline void e_lsr64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0xD340FC00u | ((sh & 63u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asr64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x9340FC00u | ((sh & 63u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_2(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD37EF400u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_3(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD37DF000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_35(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD35D7000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sxtw(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0x93407C00u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sbfx64_smi(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0x93437C00u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and32_mask_bits(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t kBits) {
    jb_emit(b, 0x12000000u | (((kBits - 1u) & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline uint32_t jit_mask_bits(uint32_t m) {
    if (m == 0u || m > 0x7FFFFFFFu || (m & (m + 1u)) != 0u) return 0u;
    uint32_t k = 0;
    while (m != 0u) { k++; m >>= 1; }
    return k;
}
static inline void e_lsr32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x53007C00u | ((sh & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asr32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x13007C00u | ((sh & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x53000000u | (((32u - sh) & 31u) << 16) | (((31u - sh) & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_eor64_asr63(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xCA80FC00u | ((rn & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_orr64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xAA000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x0A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_orr32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x2A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_eor32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x4A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mvn32(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0x2A2003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_lslv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsrv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02400u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asrv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and32_7(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x12000800u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_not7(JitBuf *b, uint32_t rd, uint32_t rn) { jb_emit(b, 0x121D7000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_ff(JitBuf *b, uint32_t rd, uint32_t rn)   { jb_emit(b, 0x12001C00u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_ffff(JitBuf *b, uint32_t rd, uint32_t rn) { jb_emit(b, 0x12003C00u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_1(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x32000000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_2(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x321F0000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_3(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x32000400u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_4(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x321E0000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_tst32_0x01(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7200001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x02(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721F001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x03(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7200041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x04(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721E001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x08(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721D001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x10(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721C001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x20(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721B001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x30(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721C041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x40(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721A001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x60(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721B041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x80(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7219001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0xC0(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721A041Fu | ((rn & 31u) << 5)); }
static inline void e_csel64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t cond) {
    jb_emit(b, 0x9A800000u | ((rm & 31u) << 16) | ((cond & 15u) << 12) | ((rn & 31u) << 5) | (rd & 31u));
}

/* Safe scaled loads/stores */
static void e_ldr64(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xF9400000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xF9400000u | (17u << 5) | (rt & 31u));
    }
}
static void e_str64(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xF9000000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xF9000000u | (17u << 5) | (rt & 31u));
    }
}
static void e_ldr32(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 3u) == 0u && (off >> 2) <= 0xFFFu) {
        jb_emit(b, 0xB9400000u | (((off >> 2) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xB9400000u | (17u << 5) | (rt & 31u));
    }
}
static void e_str32(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 3u) == 0u && (off >> 2) <= 0xFFFu) {
        jb_emit(b, 0xB9000000u | (((off >> 2) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xB9000000u | (17u << 5) | (rt & 31u));
    }
}
static void e_ldr16(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 1u) == 0u && (off >> 1) <= 0xFFFu) {
        jb_emit(b, 0x79400000u | (((off >> 1) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x79400000u | (17u << 5) | (rt & 31u));
    }
}
static void e_str16(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 1u) == 0u && (off >> 1) <= 0xFFFu) {
        jb_emit(b, 0x79000000u | (((off >> 1) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x79000000u | (17u << 5) | (rt & 31u));
    }
}
static void e_ldr8(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if (off <= 0xFFFu) {
        jb_emit(b, 0x39400000u | ((off & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x39400000u | (17u << 5) | (rt & 31u));
    }
}
static void e_str8(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if (off <= 0xFFFu) {
        jb_emit(b, 0x39000000u | ((off & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x39000000u | (17u << 5) | (rt & 31u));
    }
}
static void e_ldrd(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xFD400000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (dt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xFD400000u | (17u << 5) | (dt & 31u));
    }
}
static void e_strd(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xFD000000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (dt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xFD000000u | (17u << 5) | (dt & 31u));
    }
}
static inline void e_ldr64_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xF8607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str64_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xF8207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldr32_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldrsw_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8A07800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str32_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldr8_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0x38606800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str8_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0x38206800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldrd_idx(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }
static inline void e_strd_idx(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }

static inline void e_stp_pre(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9800000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_stp_off(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9000000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_ldp_off(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9400000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_ldp_post(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA8C00000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_stpd_off(JitBuf *b, uint32_t dt1, uint32_t dt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0x6D000000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((dt2 & 31u) << 10) | ((rn & 31u) << 5) | (dt1 & 31u));
}
static inline void e_ldpd_off(JitBuf *b, uint32_t dt1, uint32_t dt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0x6D400000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((dt2 & 31u) << 10) | ((rn & 31u) << 5) | (dt1 & 31u));
}

/* FP emitters */
static inline void e_fmov_d_x(JitBuf *b, uint32_t dd, uint32_t rn) { jb_emit(b, 0x9E670000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmov_x_d(JitBuf *b, uint32_t rd, uint32_t dn) { jb_emit(b, 0x9E660000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fmov_d_d(JitBuf *b, uint32_t dd, uint32_t dn) { jb_emit(b, 0x1E604000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmov_d_1(JitBuf *b, uint32_t dd)              { jb_emit(b, 0x1E6E1000u | (dd & 31u)); }
static inline void e_fadd(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E602800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fsub(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E603800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmul(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E600800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fdiv(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E601800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmax(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E604800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmin(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E605800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fneg(JitBuf *b, uint32_t dd, uint32_t dn)              { jb_emit(b, 0x1E614000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fsqrt(JitBuf *b, uint32_t dd, uint32_t dn)             { jb_emit(b, 0x1E61C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fabs(JitBuf *b, uint32_t dd, uint32_t dn)              { jb_emit(b, 0x1E60C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintm(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E654000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintp(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E64C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintz(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E65C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fcmp(JitBuf *b, uint32_t dn, uint32_t dm)              { jb_emit(b, 0x1E602000u | ((dm & 31u) << 16) | ((dn & 31u) << 5)); }
static inline void e_fcmp0(JitBuf *b, uint32_t dn)                          { jb_emit(b, 0x1E602008u | ((dn & 31u) << 5)); }
static inline void e_scvtf_d_w(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x1E620000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_scvtf_d_x(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x9E620000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_ucvtf_d_w(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x1E630000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_ucvtf_d_x(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x9E630000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_fcvtzs_w_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x1E780000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fcvtzs_x_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x9E780000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fcvtzu_x_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x9E790000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fjcvtzs(JitBuf *b, uint32_t rd, uint32_t dn)           { jb_emit(b, 0x1E7E0000u | ((dn & 31u) << 5) | (rd & 31u)); }

/* Branch & call emitters */
static inline void e_adr(JitBuf *b, uint32_t rd, int32_t byteOff) {
    uint32_t immlo = (uint32_t)byteOff & 3u;
    uint32_t immhi = ((uint32_t)byteOff >> 2) & 0x7FFFFu;
    jb_emit(b, 0x10000000u | (immlo << 29) | (immhi << 5) | (rd & 31u));
}
static inline void e_add64_lsl2(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_blr(JitBuf *b, uint32_t rn) { jb_emit(b, 0xD63F0000u | ((rn & 31u) << 5)); }
static inline void e_br(JitBuf *b, uint32_t rn)  { jb_emit(b, 0xD61F0000u | ((rn & 31u) << 5)); }
static inline void e_ret(JitBuf *b)              { jb_emit(b, 0xD65F03C0u); }

static inline uint32_t e_bl_raw(JitBuf *b, int32_t disp) {
    return jb_emit(b, 0x94000000u | ((uint32_t)disp & 0x03FFFFFFu));
}
static inline uint32_t e_b_raw(JitBuf *b, int32_t disp) {
    return jb_emit(b, 0x14000000u | ((uint32_t)disp & 0x03FFFFFFu));
}
static inline uint32_t e_bcond_raw(JitBuf *b, uint32_t cond, int32_t disp) {
    return jb_emit(b, 0x54000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (cond & 15u));
}
static inline uint32_t e_cbz64_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0xB4000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbnz64_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0xB5000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbz32_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0x34000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbnz32_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0x35000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}

static inline void patch_b19_local(JitBuf *b, uint32_t srcIdx, uint32_t dstIdx) {
    if (b->oom) return;
    int32_t disp = (int32_t)dstIdx - (int32_t)srcIdx;
    b->words[srcIdx] = (b->words[srcIdx] & ~((uint32_t)0x7FFFFu << 5)) | (((uint32_t)disp & 0x7FFFFu) << 5);
}
static inline void patch_b26_local(JitBuf *b, uint32_t srcIdx, uint32_t dstIdx) {
    if (b->oom) return;
    int32_t disp = (int32_t)dstIdx - (int32_t)srcIdx;
    b->words[srcIdx] = (b->words[srcIdx] & ~0x03FFFFFFu) | ((uint32_t)disp & 0x03FFFFFFu);
}

static void e_call_helper(JitBuf *b, uint32_t helperOff) {
    e_ldr64(b, 16, R_HELPERS, helperOff);
    e_blr(b, 16);
    if (b->zeroX21OnHelper) e_mov64(b, 21, R_ZR);
}
static inline void e_load_reg(JitBuf *b, uint32_t rt, uint32_t regIdx)  { e_ldr64(b, rt, R_REGS, regIdx * 8u); }
static inline void e_store_reg(JitBuf *b, uint32_t rt, uint32_t regIdx) { e_str64(b, rt, R_REGS, regIdx * 8u); }
static inline void e_cmp32_val(JitBuf *b, uint32_t rn, uint32_t imm, uint32_t tmp) {
    if (imm <= 0xFFFu) { e_cmp32_imm(b, rn, imm); }
    else { e_imm32(b, tmp, imm); e_cmp32(b, rn, tmp); }
}

/* Inline SmallValue unpack: input w0 (sv), output x0 (JSValue). Clobbers x1, x9, d0.
 * Keeps ONLY the 3 hottest cases (OBJECT, SMI, BOXED_DOUBLE) in mainB for tight icache;
 * IMMEDIATE / STRING / CLOSURE / CELL stay 100% inline (zero C call!) in coldB! */
static void e_unpack_sv_inline(JitCtx *jc, JitBuf *b) {
    e_and32_7(b, 9, 0);
    /* CH_STAG_OBJECT (0) */
    uint32_t brNotObj = e_cbnz32_raw(b, 9, 0);
    e_mov32(b, 0, 0);
    e_movk64(b, 0, 0xFFFEu, 3);
    uint32_t brDoneObj = e_b_raw(b, 0);

    /* CH_STAG_SMI (3) */
    patch_b19_local(b, brNotObj, b->len);
    e_cmp32_imm(b, 9, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 0, 0, 3);
    e_scvtf_d_w(b, 0, 0);
    e_fmov_x_d(b, 0, 0);
    uint32_t brDoneSmi = e_b_raw(b, 0);

    /* CH_STAG_BOXED_DOUBLE (2) */
    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 9, CH_STAG_BOXED_DOUBLE);
    uint32_t coldStart = jc->coldB.len;
    uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotBox, FIX_BC19, TGT_COLD, coldStart);
    e_and32_not7(b, 9, 0);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr64(b, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));

    /* Cold inline handler in coldB: IMMEDIATE, STRING, CLOSURE, CELL -> fallback unpackSv */
    JitBuf *cb = &jc->coldB;
    e_cmp32_imm(cb, 9, CH_STAG_IMMEDIATE);
    uint32_t brNotImm = e_bcond_raw(cb, A64_NE, 0);
    e_cmp32_imm(cb, 0, CH_SV_NULL);
    uint32_t brNotNull = e_bcond_raw(cb, A64_NE, 0);
    e_imm64(cb, 0, CH_ETAG_NULL);
    uint32_t brDoneNull = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotNull, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_UNDEFINED);
    uint32_t brNotUnd = e_bcond_raw(cb, A64_NE, 0);
    e_mov64(cb, 0, R_UNDEF);
    uint32_t brDoneUnd = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotUnd, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_FALSE);
    uint32_t brNotF = e_bcond_raw(cb, A64_NE, 0);
    e_imm64(cb, 0, CH_ETAG_FALSE);
    uint32_t brDoneF = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotF, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_TRUE);
    uint32_t brNotT = e_bcond_raw(cb, A64_NE, 0);
    e_imm64(cb, 0, CH_ETAG_TRUE);
    uint32_t brDoneT = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotImm, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_STRING);
    uint32_t brNotStr = e_bcond_raw(cb, A64_NE, 0);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFCu, 3);
    uint32_t brDoneStr = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotStr, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_CLOSURE);
    uint32_t brNotCl = e_bcond_raw(cb, A64_NE, 0);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFDu, 3);
    uint32_t brDoneCl = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotCl, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_CELL);
    uint32_t brNotCell = e_bcond_raw(cb, A64_NE, 0);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFFu, 3);
    uint32_t brDoneCell = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotT, cb->len);
    patch_b19_local(cb, brNotCell, cb->len);
    e_mov32(cb, 1, 0);
    e_mov64(cb, 0, R_CAGE);
    e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, unpackSv));

    uint32_t coldDone = cb->len;
    patch_b26_local(cb, brDoneNull, coldDone);
    patch_b26_local(cb, brDoneUnd, coldDone);
    patch_b26_local(cb, brDoneF, coldDone);
    patch_b26_local(cb, brDoneT, coldDone);
    patch_b26_local(cb, brDoneStr, coldDone);
    patch_b26_local(cb, brDoneCl, coldDone);
    patch_b26_local(cb, brDoneCell, coldDone);
    uint32_t brBack = e_b_raw(cb, 0);

    uint32_t doneIdx = b->len;
    patch_b26_local(b, brDoneObj, doneIdx);
    patch_b26_local(b, brDoneSmi, doneIdx);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, doneIdx);
}

/* Inline SmallValue pack: input x1 (JSValue), output w2 (SmallValue).
 * When allowBoxDouble != 0, boxes non-SMI doubles inline in nursery (if !gcStress and space fits).
 * If containerFlagsReg != 0xFF and container is unremembered old-gen, skips nursery boxing and bails.
 * On failure jumps to `coldFailIdx` in coldBuf. Clobbers x9, x11, d0, d1. Preserves x0, x1, x10, x12..x15. */
static void e_pack_sv_inline(
    JitCtx *jc, JitBuf *b, uint32_t coldFailIdx,
    int allowBoxDouble, uint8_t boxFlags, uint32_t containerFlagsReg
) {
    uint8_t st = (b == &jc->coldB) ? 1u : 0u;
    e_cmp64(b, 1, R_TAGBASE);
    uint32_t brNotNum = e_bcond_raw(b, A64_HS, 0);
    e_fmov_d_x(b, 0, 1);
    /* FJCVTZS sets Z=1 iff exact int32 (excluding -0.0, NaN, Inf, fractional, out-of-range)! */
    e_fjcvtzs(b, 9, 0);
    uint32_t brNonInt = e_bcond_raw(b, A64_NE, 0);
    e_lsl32(b, 2, 9, 3);
    e_asr32(b, 11, 2, 3);
    e_cmp32(b, 9, 11);
    uint32_t brRange = e_bcond_raw(b, A64_NE, 0);
    e_orr32_3(b, 2, 2);
    uint32_t brDoneSmi = e_b_raw(b, 0);

    uint32_t brDoneBox = 0;
    if (allowBoxDouble) {
        uint32_t boxBlk = b->len;
        patch_b19_local(b, brNonInt, boxBlk);
        patch_b19_local(b, brRange, boxBlk);
        if (containerFlagsReg != 0xFFu) {
            /* If container is old-gen and not yet remembered, bail so WB runs without wasted alloc */
            e_tst32_0x08(b, containerFlagsReg);
            uint32_t brCNurs = e_bcond_raw(b, A64_EQ, 0);
            e_tst32_0x04(b, containerFlagsReg);
            uint32_t brNeedWb = e_bcond_raw(b, A64_EQ, 0);
            jc_add_fixup(jc, st, brNeedWb, FIX_BC19, TGT_COLD, coldFailIdx);
            patch_b19_local(b, brCNurs, b->len);
        }
        e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
        uint32_t brStress = e_cbnz32_raw(b, 9, 0);
        jc_add_fixup(jc, st, brStress, FIX_BC19, TGT_COLD, coldFailIdx);
        e_ldr32(b, 2, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add32_imm(b, 9, 2, (uint32_t)sizeof(ChBoxedDoubleCell));
        e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
        e_cmp32(b, 9, 11);
        uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
        jc_add_fixup(jc, st, brOom, FIX_BC19, TGT_COLD, coldFailIdx);
        e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add64_uxtw(b, 9, R_CAGE, 2, 0);
        uint64_t hdrWord = (uint64_t)CH_CELL_BOXED_DOUBLE | ((uint64_t)boxFlags << 8);
        e_imm64(b, 11, hdrWord);
        e_str64(b, 11, 9, 0);
        e_str64(b, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        e_orr32_2(b, 2, 2);
        brDoneBox = e_b_raw(b, 0);
    } else {
        jc_add_fixup(jc, st, brNonInt, FIX_BC19, TGT_COLD, coldFailIdx);
        jc_add_fixup(jc, st, brRange, FIX_BC19, TGT_COLD, coldFailIdx);
    }

    patch_b19_local(b, brNotNum, b->len);
    e_lsr64(b, 9, 1, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 11);
    uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
    e_mov32(b, 2, 1);

    /* Cold tag packing (STRING, CLOSURE, CELL, UNDEF, NULL, FALSE, TRUE): split to coldB when emitting in mainB! */
    JitBuf *pb = (st == 0u) ? &jc->coldB : b;
    uint8_t pSt = (st == 0u) ? 1u : st;
    uint32_t brDoneObj = 0;
    if (st == 0u) {
        jc_add_fixup(jc, 0, brNotObj, FIX_BC19, TGT_COLD, pb->len);
    } else {
        brDoneObj = e_b_raw(b, 0);
        patch_b19_local(b, brNotObj, b->len);
    }

    e_cmp32_val(pb, 9, 0xFFFCu, 11);
    uint32_t brNotStr = e_bcond_raw(pb, A64_NE, 0);
    e_orr32_1(pb, 2, 1);
    uint32_t brDoneStr = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotStr, pb->len);
    e_cmp32_val(pb, 9, 0xFFFDu, 11);
    uint32_t brNotCl = e_bcond_raw(pb, A64_NE, 0);
    e_orr32_4(pb, 2, 1);
    uint32_t brDoneCl = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotCl, pb->len);
    e_cmp32_val(pb, 9, 0xFFFFu, 11);
    uint32_t brNotCell = e_bcond_raw(pb, A64_NE, 0);
    e_add32_imm(pb, 2, 1, CH_STAG_CELL); /* 8-byte aligned cell ptr -> +5 == |5 */
    uint32_t brDoneCell = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotCell, pb->len);
    e_cmp64(pb, 1, R_UNDEF);
    uint32_t brNotUndef = e_bcond_raw(pb, A64_NE, 0);
    e_movz32(pb, 2, CH_SV_UNDEFINED, 0);
    uint32_t brDoneUndef = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotUndef, pb->len);
    e_imm64(pb, 11, CH_ETAG_NULL);
    e_cmp64(pb, 1, 11);
    uint32_t brNotNull = e_bcond_raw(pb, A64_NE, 0);
    e_movz32(pb, 2, CH_SV_NULL, 0);
    uint32_t brDoneNull = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotNull, pb->len);
    e_imm64(pb, 11, CH_ETAG_FALSE);
    e_cmp64(pb, 1, 11);
    uint32_t brNotFalse = e_bcond_raw(pb, A64_NE, 0);
    e_movz32(pb, 2, CH_SV_FALSE, 0);
    uint32_t brDoneFalse = e_b_raw(pb, 0);

    patch_b19_local(pb, brNotFalse, pb->len);
    e_imm64(pb, 11, CH_ETAG_TRUE);
    e_cmp64(pb, 1, 11);
    uint32_t brNotTrue = e_bcond_raw(pb, A64_NE, 0);
    jc_add_fixup(jc, pSt, brNotTrue, FIX_BC19, TGT_COLD, coldFailIdx);
    e_movz32(pb, 2, CH_SV_TRUE, 0);

    uint32_t coldPackBack = 0;
    if (st == 0u) {
        uint32_t pDone = pb->len;
        patch_b26_local(pb, brDoneStr, pDone);
        patch_b26_local(pb, brDoneCl, pDone);
        patch_b26_local(pb, brDoneCell, pDone);
        patch_b26_local(pb, brDoneUndef, pDone);
        patch_b26_local(pb, brDoneNull, pDone);
        patch_b26_local(pb, brDoneFalse, pDone);
        coldPackBack = e_b_raw(pb, 0);
    }

    uint32_t doneIdx = b->len;
    patch_b26_local(b, brDoneSmi, doneIdx);
    if (allowBoxDouble) patch_b26_local(b, brDoneBox, doneIdx);
    if (st == 0u) {
        jc_add_fixup(jc, 1, coldPackBack, FIX_B26, TGT_MAIN, doneIdx);
    } else {
        patch_b26_local(b, brDoneObj, doneIdx);
        patch_b26_local(b, brDoneStr, doneIdx);
        patch_b26_local(b, brDoneCl, doneIdx);
        patch_b26_local(b, brDoneCell, doneIdx);
        patch_b26_local(b, brDoneUndef, doneIdx);
        patch_b26_local(b, brDoneNull, doneIdx);
        patch_b26_local(b, brDoneFalse, doneIdx);
    }
}

static inline void e_pack_sv_noalloc(JitCtx *jc, JitBuf *b, uint32_t coldFailIdx) {
    e_pack_sv_inline(jc, b, coldFailIdx, 0, 0, 0xFFu);
}

/* Exact generational write-barrier guard for storing `sv` (in w2) into a container at
 * `ptrReg` (`R_CAGE + containerOff`) whose header.flags is in `flagsReg`.
 * Records `containerOff` into `vm->remBuf` inline in coldB (setting CH_FLAG_REMEMBERED) and
 * jumps to `coldFailIdx` ONLY when `vm->remBuf` is full or NULL! Clobbers x9, x11. */
static void e_emit_wb_guard(JitCtx *jc, JitBuf *b, uint32_t ptrReg, uint32_t flagsReg, uint32_t coldFailIdx) {
    uint8_t st = (b == &jc->coldB) ? 1u : 0u;
    e_tst32_0x08(b, flagsReg); /* CH_FLAG_OLD_GEN */
    uint32_t brNurs = e_bcond_raw(b, A64_EQ, 0);
    e_tst32_0x04(b, flagsReg); /* CH_FLAG_REMEMBERED */
    uint32_t brRem = e_bcond_raw(b, A64_NE, 0);
    e_and32_7(b, 9, 2);
    e_cmp32_imm(b, 9, CH_STAG_SMI);
    uint32_t brSmi = e_bcond_raw(b, A64_EQ, 0);
    e_cmp32_imm(b, 9, CH_STAG_IMMEDIATE);
    uint32_t brImm = e_bcond_raw(b, A64_EQ, 0);
    e_cmp32_imm(b, 9, CH_STAG_HOST_CAP);
    uint32_t brHost = e_bcond_raw(b, A64_EQ, 0);
    e_and32_not7(b, 9, 2); /* heap offset */
    uint32_t brNull = e_cbz32_raw(b, 9, 0);
    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, barrierLimit));
    e_cmp32(b, 9, 11);
    if (st == 0u) {
        JitBuf *cb = &jc->coldB;
        uint32_t wbCold = cb->len;
        e_ldr32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_ldr32(cb, 11, R_VM, (uint32_t)offsetof(ChVmState, remCap));
        e_cmp32(cb, 9, 11);
        e_bcond_raw(cb, A64_HS, (int32_t)coldFailIdx - (int32_t)cb->len);
        e_ldr64(cb, 11, R_VM, (uint32_t)offsetof(ChVmState, remBuf));
        e_cbz64_raw(cb, 11, (int32_t)coldFailIdx - (int32_t)cb->len);
        e_add64_lsl2(cb, 11, 11, 9);
        e_add32_imm(cb, 9, 9, 1);
        e_str32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_sub64_reg(cb, 9, ptrReg, R_CAGE);
        e_str32(cb, 9, 11, 0);
        e_orr32_4(cb, 9, flagsReg);
        e_str8(cb, 9, ptrReg, (uint32_t)offsetof(ChCellHeader, flags));
        uint32_t brWbDone = e_b_raw(cb, 0);

        uint32_t brNeedWb = e_bcond_raw(b, A64_LO, 0);
        jc_add_fixup(jc, 0, brNeedWb, FIX_BC19, TGT_COLD, wbCold);
        uint32_t okIdx = b->len;
        jc_add_fixup(jc, 1, brWbDone, FIX_B26, TGT_MAIN, okIdx);
        patch_b19_local(b, brNurs, okIdx);
        patch_b19_local(b, brRem, okIdx);
        patch_b19_local(b, brSmi, okIdx);
        patch_b19_local(b, brImm, okIdx);
        patch_b19_local(b, brHost, okIdx);
        patch_b19_local(b, brNull, okIdx);
    } else {
        uint32_t brNoWb = e_bcond_raw(b, A64_HS, 0);
        e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, remCap));
        e_cmp32(b, 9, 11);
        jc_add_fixup(jc, 1, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, coldFailIdx);
        e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, remBuf));
        jc_add_fixup(jc, 1, e_cbz64_raw(b, 11, 0), FIX_BC19, TGT_COLD, coldFailIdx);
        e_add64_lsl2(b, 11, 11, 9);
        e_add32_imm(b, 9, 9, 1);
        e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_sub64_reg(b, 9, ptrReg, R_CAGE);
        e_str32(b, 9, 11, 0);
        e_orr32_4(b, 9, flagsReg);
        e_str8(b, 9, ptrReg, (uint32_t)offsetof(ChCellHeader, flags));
        uint32_t okIdx = b->len;
        patch_b19_local(b, brNoWb, okIdx);
        patch_b19_local(b, brNurs, okIdx);
        patch_b19_local(b, brRem, okIdx);
        patch_b19_local(b, brSmi, okIdx);
        patch_b19_local(b, brImm, okIdx);
        patch_b19_local(b, brHost, okIdx);
        patch_b19_local(b, brNull, okIdx);
    }
}

static void e_check_status_cold(JitCtx *jc, JitBuf *b, uint32_t stream) {
    uint32_t brOk = e_cbz32_raw(b, 0, 0);
    if (jc->hasTry) {
        e_cmp32_imm(b, 0, CH_DISPATCH_THROW);
        uint32_t brThrow = e_bcond_raw(b, A64_EQ, 0);
        jc_add_fixup(jc, stream, brThrow, FIX_BC19, TGT_UNWIND, 0);
    }
    uint32_t brErr = e_b_raw(b, 0);
    jc_add_fixup(jc, stream, brErr, FIX_B26, TGT_RET_EPIL, 0);
    patch_b19_local(b, brOk, b->len);
}

/* Direct JIT-to-JIT (fastEntry +128) / AOT call in mainB.
 * Input: x0 = callee, x1 = thisVal. On any miss branches to `coldCallIdx`. */
static void e_emit_direct_call(JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t argBase, uint32_t argc, uint32_t coldCallIdx) {
    uint8_t st = (b == &jc->coldB) ? 1u : 0u;
    /* 1. Check ch_is_closure(x0) */
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, st, br1, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 2. clOff = (uint32_t)x0; clPtr = cage + clOff; reject CH_FLAG_CLASS_CTOR */
    e_mov32(b, 2, 0);
    e_add64_uxtw(b, 10, R_CAGE, 2, 0);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9);
    uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, st, br2, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 3. fnId < vm->numFuncs */
    e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra));
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
    e_cmp32(b, 3, 9);
    uint32_t br3 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, st, br3, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 4. cfm = vm->funcs + fnId * sizeof(ChFuncMeta) */
    e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, funcs));
    e_imm32(b, 12, (uint32_t)sizeof(ChFuncMeta));
    e_madd64(b, 11, 3, 12, 11);

    /* 5. Check cfm->pad1 == (uint16_t)vm->padFast and cfm->aotFn != NULL */
    e_ldr16(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad1));
    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, padFast));
    e_cmp32(b, 9, 10);
    uint32_t br4 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, st, br4, FIX_BC19, TGT_COLD, coldCallIdx);

    e_ldr64(b, 16, 11, (uint32_t)offsetof(ChFuncMeta, aotFn));
    uint32_t br5 = e_cbz64_raw(b, 16, 0);
    jc_add_fixup(jc, st, br5, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 6. Check vm->aotDepth < CH_AOT_MAX_DEPTH */
    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_cmp32_imm(b, 14, CH_AOT_MAX_DEPTH);
    uint32_t br6 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, st, br6, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 7. nxt = fp + 1; check nxt < vm->frameEnd */
    e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
    e_add64_reg(b, 12, R_FP, 12);
    e_ldr64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
    e_cmp64(b, 12, 9);
    uint32_t br7 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, st, br7, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 8. newRegs = regs + jc->numRegs; check newRegs + cRegs <= vm->regEnd && cRegs >= argc */
    e_ldr16(b, 4, 11, (uint32_t)offsetof(ChFuncMeta, numRegs));
    uint32_t callerRegBytes = jc->numRegs * 8u;
    if (callerRegBytes <= 0xFFFu) {
        e_add64_imm(b, 13, R_REGS, callerRegBytes);
    } else {
        e_imm32(b, 13, callerRegBytes);
        e_add64_reg(b, 13, R_REGS, 13);
    }
    e_add64_uxtw(b, 9, 13, 4, 3);
    e_ldr64(b, 10, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
    e_cmp64(b, 9, 10);
    uint32_t br8 = e_bcond_raw(b, A64_HI, 0);
    jc_add_fixup(jc, st, br8, FIX_BC19, TGT_COLD, coldCallIdx);

    if (argc > 0u) {
        e_cmp32_val(b, 4, argc, 9);
        uint32_t brArity = e_bcond_raw(b, A64_LO, 0);
        jc_add_fixup(jc, st, brArity, FIX_BC19, TGT_COLD, coldCallIdx);
        for (uint32_t k = 0; k < argc; k++) {
            e_load_reg(b, 9, argBase + k);
            e_str64(b, 9, 13, k * 8u);
        }
    }

    /* Fill remaining newRegs[argc .. cRegs-1] with R_UNDEF */
    e_imm32(b, 9, argc);
    e_cmp32(b, 9, 4);
    uint32_t brFillSkip = e_bcond_raw(b, A64_HS, 0);
    uint32_t fillLoop = b->len;
    e_str64_idx(b, R_UNDEF, 13, 9);
    e_add32_imm(b, 9, 9, 1);
    e_cmp32(b, 9, 4);
    e_bcond_raw(b, A64_LO, (int32_t)fillLoop - (int32_t)b->len);
    patch_b19_local(b, brFillSkip, b->len);

    /* Populate nxt frame */
    e_str64(b, 13, 12, (uint32_t)offsetof(ChCallFrame, regs));
    uint32_t argByteOff = argBase * 8u;
    if (argByteOff <= 0xFFFu) {
        e_add64_imm(b, 9, R_REGS, argByteOff);
    } else {
        e_imm32(b, 9, argByteOff);
        e_add64_reg(b, 9, R_REGS, 9);
    }
    e_str64(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argPtr));
    e_str32(b, 3, 12, (uint32_t)offsetof(ChCallFrame, fnId));
    e_str32(b, 2, 12, (uint32_t)offsetof(ChCallFrame, closure));
    e_str64(b, 1, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
    e_str64(b, R_UNDEF, 12, (uint32_t)offsetof(ChCallFrame, newTarget));
    e_imm32(b, 9, argc);
    e_str16(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argc));
    e_str8(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, tryDepth));
    e_str32(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, pad));
    e_str64(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, savedIp)); /* no interpreter ip (JSVM.framePc) */

    /* vm->fp = nxt; vm->aotDepth++ */
    e_str64(b, 12, R_VM, (uint32_t)offsetof(ChVmState, fp));
    e_add32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

    /* Check if callee is a JIT function (CH_FUNC_FLAG_JIT == 0x80) -> fastEntry at +128! */
    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad0));
    e_tst32_0x80(b, 9);
    uint32_t brNotJit = e_bcond_raw(b, A64_EQ, 0);
    /* Fast JIT-to-JIT call: x0 = nxt, x1 = newRegs; returns w0 = status, x1 = retVal */
    e_add64_imm(b, 16, 16, CH_JIT_FAST_ENTRY_BYTES);
    e_mov64(b, 0, 12);
    e_mov64(b, 1, 13);
    e_blr(b, 16);
    uint32_t brDoneCall = e_b_raw(b, 0);

    /* Non-JIT AOT callee: standard ChAotFn(vm, nxt, &scratch0) */
    patch_b19_local(b, brNotJit, b->len);
    e_str64(b, R_UNDEF, R_SP, jc->scratch0Off);
    e_mov64(b, 0, R_VM);
    e_mov64(b, 1, 12);
    e_add64_imm(b, 2, R_SP, jc->scratch0Off);
    e_blr(b, 16);
    e_ldr64(b, 1, R_SP, jc->scratch0Off);

    patch_b26_local(b, brDoneCall, b->len);
    /* Restore vm->aotDepth-- and vm->fp = fp (preserving w0=status, x1=retVal!) */
    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_sub32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

    e_check_status_cold(jc, b, st);
    e_store_reg(b, 1, dst);
}

/* -------------------------------------------------------------------------
 * Bytecode Analysis: Read Counts & Inner Numeric Loop Detection
 * ------------------------------------------------------------------------- */

static uint32_t jit_insn_words(uint32_t w) {
    return ch_insn_word_count(w);
}

/* Exact per-instruction register read/write queries for CFG liveness */
static int jit_insn_reads_reg(uint32_t w, uint32_t reg) {
    uint32_t op = w & 0xFFu;
    uint32_t a = (w >> 8) & 0xFFu;
    uint32_t b = (w >> 16) & 0xFFu;
    uint32_t c = (w >> 24) & 0xFFu;
    switch (op) {
        case CH_OP_NOP: case CH_OP_LOAD_CONST: case CH_OP_LOAD_INT: case CH_OP_LOAD_IMM:
        case CH_OP_LOAD_STR: case CH_OP_JMP: case CH_OP_NEW_OBJECT: case CH_OP_NEW_ARRAY:
        case CH_OP_NEW_OBJ_BUF: case CH_OP_NEW_ARR_BUF:
        case CH_OP_NEW_CLOSURE: case CH_OP_GET_UPVAL: case CH_OP_GET_GLOBAL:
        case CH_OP_ENTER_TRY: case CH_OP_LEAVE_TRY: case CH_OP_LOAD_THIS:
        case CH_OP_LOAD_ARGUMENTS:
            return 0;
        case CH_OP_MOVE: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
        case CH_OP_GET_PROP: case CH_OP_GET_LENGTH: case CH_OP_NEW_CELL:
        case CH_OP_LOAD_CELL: case CH_OP_TYPEOF:
            return reg == b;
        case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: case CH_OP_MOD:
        case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
        case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
        case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
        case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
        case CH_OP_GET_ELEM: case CH_OP_INSTANCEOF: case CH_OP_SUPER_INIT:
            return (reg == b) || (reg == c);
        case CH_OP_SET_ELEM:
            return (reg == a) || (reg == b) || (reg == c);
        case CH_OP_SET_PROP: case CH_OP_ARRAY_PUSH: case CH_OP_STORE_CELL: case CH_OP_SET_PROTO:
            return (reg == a) || (reg == b);
        case CH_OP_SET_CL_UPVAL:
            return (reg == a) || (reg == c);
        case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: case CH_OP_SET_GLOBAL:
        case CH_OP_RET: case CH_OP_THROW: case CH_OP_INC_REG: case CH_OP_DEC_REG:
            return reg == a;
        case CH_OP_CALL: case CH_OP_CALL_METHOD: case CH_OP_CONSTRUCT:
            return (reg >= b) && (reg <= b + c);
        case CH_OP_CALL_THIS:
        case CH_OP_TAIL_CALL:
            return (reg >= b) && (reg <= b + c + 1u);
        case CH_OP_SWITCH_INT:
        case CH_OP_SWITCH_STR:
            return reg == a;
        default:
            return 1;
    }
}

static int jit_insn_kills_reg(uint32_t w, uint32_t reg, int hasTry) {
    uint32_t op = w & 0xFFu;
    uint32_t a = (w >> 8) & 0xFFu;
    if (reg != a) return 0;
    /* Caller already verified !jit_insn_reads_reg(w, reg). */
    switch (op) {
        case CH_OP_LOAD_CONST: case CH_OP_LOAD_INT: case CH_OP_LOAD_IMM:
        case CH_OP_MOVE: case CH_OP_GET_UPVAL: case CH_OP_LOAD_THIS:
            return 1;
        case CH_OP_LOAD_STR: case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL:
        case CH_OP_DIV: case CH_OP_MOD: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
        case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
        case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
        case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
        case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
        case CH_OP_NEW_OBJECT: case CH_OP_NEW_ARRAY: case CH_OP_NEW_OBJ_BUF: case CH_OP_NEW_ARR_BUF: case CH_OP_GET_PROP:
        case CH_OP_GET_ELEM: case CH_OP_GET_LENGTH: case CH_OP_NEW_CLOSURE:
        case CH_OP_NEW_CELL: case CH_OP_LOAD_CELL: case CH_OP_GET_GLOBAL:
        case CH_OP_CALL: case CH_OP_CALL_THIS: case CH_OP_TAIL_CALL: case CH_OP_CALL_METHOD: case CH_OP_CONSTRUCT:
        case CH_OP_TYPEOF: case CH_OP_INSTANCEOF: case CH_OP_SUPER_INIT: case CH_OP_LOAD_ARGUMENTS:
            return !hasTry;
        default:
            return 0;
    }
}

/* Exact sound CFG liveness query: returns 1 iff `reg` is guaranteed NEVER read
 * before being overwritten (or exiting the function) on ANY path from `startPc`. */
static int jit_reg_is_dead_at(
    const uint32_t *canon, uint32_t codeLen, int hasTry, uint32_t startPc, uint32_t reg
) {
    if (codeLen > CH_JIT_MAX_CODE_LEN) return 0;
    uint8_t vis[(CH_JIT_MAX_CODE_LEN + 7u) / 8u];
    memset(vis, 0, (size_t)((codeLen + 7u) >> 3));
    uint16_t stack[128];
    uint32_t top = 0;
    if (startPc < codeLen) stack[top++] = (uint16_t)startPc;
    while (top > 0u) {
        uint32_t p = stack[--top];
        while (p < codeLen) {
            if ((vis[p >> 3] >> (p & 7u)) & 1u) break;
            vis[p >> 3] |= (uint8_t)(1u << (p & 7u));
            uint32_t w = canon[p];
            uint32_t op = w & 0xFFu;
            if (jit_insn_reads_reg(w, reg)) return 0;
            if (jit_insn_kills_reg(w, reg, hasTry)) break;
            if (op == CH_OP_RET) break;
            if (op == CH_OP_THROW) {
                if (!hasTry) break;
                return 0;
            }
            if (op == CH_OP_JMP) {
                int32_t sbx = (int32_t)(int16_t)(w >> 16);
                p = (uint32_t)((int32_t)p + 1 + sbx);
                continue;
            }
            if (op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE || op == CH_OP_ENTER_TRY) {
                int32_t sbx = (int32_t)(int16_t)(w >> 16);
                uint32_t tgt = (uint32_t)((int32_t)p + 1 + sbx);
                if (top >= 128u) return 0;
                stack[top++] = (uint16_t)tgt;
                p += 1u;
                continue;
            }
            if (op == CH_OP_SWITCH_INT || op == CH_OP_SWITCH_STR) {
                return 0;
            }
            p += jit_insn_words(w);
        }
    }
    return 1;
}

static inline int jit_cmp_jmp_dead(
    const uint32_t *canon, uint32_t codeLen, int hasTry, uint32_t jmpPc, uint32_t cmpDstReg
) {
    int32_t jSbx = (int32_t)(int16_t)(canon[jmpPc] >> 16);
    uint32_t tgtPc = (uint32_t)((int32_t)jmpPc + 1 + jSbx);
    return jit_reg_is_dead_at(canon, codeLen, hasTry, jmpPc + 1u, cmpDstReg) &&
           jit_reg_is_dead_at(canon, codeLen, hasTry, tgtPc, cmpDstReg);
}

/* Detect clean, disjoint innermost numeric / array loops eligible for:
 *   - Tier A (isIntLoop = 1): exact int64_t scalar regs (up to 10 GP regs) + up to 2 hoisted arrays
 *   - Tier B (isIntLoop = 0): unboxed double regs (d8..d15) + up to 4 hoisted arrays */
static uint32_t jit_find_promo_loops(
    const uint32_t *canon, uint32_t codeLen, int hasTry, const ChFuncMeta *fm,
    const uint8_t *isTarget,
    JitLoopInfo outLoops[JIT_MAX_LOOPS]
) {
    uint32_t count = 0;
    for (uint32_t backPc = 0; backPc < codeLen && count < JIT_MAX_LOOPS; ) {
        uint32_t w = canon[backPc];
        uint32_t op = w & 0xFFu;
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            if (sbx < 0) {
                uint32_t hdrPc = (uint32_t)((int32_t)backPc + 1 + sbx);
                if (hdrPc < backPc && (backPc - hdrPc) <= 160u) {
                    int ok = 1;
                    for (uint32_t k = 0; k < count; k++) {
                        if (!(backPc < outLoops[k].hdrPc || hdrPc > outLoops[k].backPc)) { ok = 0; break; }
                    }
                    if (ok) {
                        uint32_t scan = 0;
                        while (scan < codeLen) {
                            uint32_t sw = canon[scan];
                            uint32_t sop = sw & 0xFFu;
                            if (sop == CH_OP_JMP || sop == CH_OP_JMP_FALSE || sop == CH_OP_JMP_TRUE || sop == CH_OP_ENTER_TRY) {
                                int32_t ssbx = (int32_t)(int16_t)(sw >> 16);
                                uint32_t tgt = (uint32_t)((int32_t)scan + 1 + ssbx);
                                if (scan < hdrPc || scan > backPc) {
                                    if (tgt > hdrPc && tgt <= backPc) { ok = 0; break; }
                                } else {
                                    if (ssbx < 0 && scan != backPc) { ok = 0; break; }
                                }
                            }
                            scan += jit_insn_words(sw);
                        }
                    }

                    uint16_t useScore[256];
                    uint8_t written[256];
                    uint8_t isArrReg[256];
                    uint8_t arrWritten[256];
                    uint8_t nonNumReg[256];
                    memset(useScore, 0, sizeof(useScore));
                    memset(written, 0, sizeof(written));
                    memset(isArrReg, 0, sizeof(isArrReg));
                    memset(arrWritten, 0, sizeof(arrWritten));
                    memset(nonNumReg, 0, sizeof(nonNumReg));

                    int hasDiv = 0;
                    int hasNonIntConst = 0;
                    int hasBitwise = 0;
                    int usesGetLength = 0;
                    int hasElemOp = 0;
                    uint8_t upvalIdxList[JIT_MAX_HOIST_UPVALS];
                    uint8_t upvalIsCellList[JIT_MAX_HOIST_UPVALS];
                    uint32_t numUpvalHoist = 0;

                    if (ok) {
                        uint32_t p = hdrPc;
                        while (p <= backPc) {
                            uint32_t lw = canon[p];
                            uint32_t lop = lw & 0xFFu;
                            uint32_t la = (lw >> 8) & 0xFFu;
                            uint32_t lb = (lw >> 16) & 0xFFu;
                            uint32_t lc = (lw >> 24) & 0xFFu;
                            uint32_t lbx = lw >> 16;

                            /* Fused GET_UPVAL + LOAD_CELL (+ optional CMP + JMP) */
                            if (lop == CH_OP_GET_UPVAL && p + 1u <= backPc && !isTarget[p + 1u] &&
                                (canon[p + 1u] & 0xFFu) == CH_OP_LOAD_CELL &&
                                ((canon[p + 1u] >> 16) & 0xFFu) == la) {
                                uint32_t dst = (canon[p + 1u] >> 8) & 0xFFu;
                                if (dst == la || jit_reg_is_dead_at(canon, codeLen, hasTry, p + 2u, la)) {
                                    int seen = 0;
                                    for (uint32_t u = 0; u < numUpvalHoist; u++) {
                                        if (upvalIdxList[u] == (uint8_t)lb && upvalIsCellList[u] == 1u) { seen = 1; break; }
                                    }
                                    if (!seen && numUpvalHoist < JIT_MAX_HOIST_UPVALS) {
                                        upvalIdxList[numUpvalHoist] = (uint8_t)lb;
                                        upvalIsCellList[numUpvalHoist] = 1u;
                                        numUpvalHoist++;
                                    }
                                    /* Check 4-word GET_UPVAL + LOAD_CELL + CMP + JMP_FALSE/TRUE */
                                    if (p + 3u <= backPc && !isTarget[p + 2u] && !isTarget[p + 3u]) {
                                        uint32_t w3 = canon[p + 2u];
                                        uint32_t op3 = w3 & 0xFFu;
                                        uint32_t a3 = (w3 >> 8) & 0xFFu;
                                        uint32_t b3 = (w3 >> 16) & 0xFFu;
                                        uint32_t c3 = (w3 >> 24) & 0xFFu;
                                        uint32_t w4 = canon[p + 3u];
                                        uint32_t op4 = w4 & 0xFFu;
                                        if (op3 >= CH_OP_LT && op3 <= CH_OP_STRICT_NEQ &&
                                            ((c3 == dst && b3 != dst) || (b3 == dst && c3 != dst)) &&
                                            (op4 == CH_OP_JMP_FALSE || op4 == CH_OP_JMP_TRUE) &&
                                            ((w4 >> 8) & 0xFFu) == a3 &&
                                            jit_cmp_jmp_dead(canon, codeLen, hasTry, p + 3u, a3) &&
                                            (a3 == dst || jit_reg_is_dead_at(canon, codeLen, hasTry, p + 3u, dst))) {
                                            uint32_t other = (c3 == dst) ? b3 : c3;
                                            useScore[other] += 2;
                                            p += 4u;
                                            continue;
                                        }
                                    }
                                    written[dst] = 1; useScore[dst] += 2;
                                    p += 2u;
                                    continue;
                                }
                            }

                            /* Fused GET_UPVAL (direct) + CMP + JMP_FALSE/TRUE */
                            if (lop == CH_OP_GET_UPVAL && p + 2u <= backPc && !isTarget[p + 1u] && !isTarget[p + 2u]) {
                                uint32_t w2 = canon[p + 1u];
                                uint32_t op2 = w2 & 0xFFu;
                                uint32_t a2 = (w2 >> 8) & 0xFFu;
                                uint32_t b2 = (w2 >> 16) & 0xFFu;
                                uint32_t c2 = (w2 >> 24) & 0xFFu;
                                uint32_t w3 = canon[p + 2u];
                                uint32_t op3 = w3 & 0xFFu;
                                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                                    ((c2 == la && b2 != la) || (b2 == la && c2 != la)) &&
                                    (op3 == CH_OP_JMP_FALSE || op3 == CH_OP_JMP_TRUE) &&
                                    ((w3 >> 8) & 0xFFu) == a2 &&
                                    jit_cmp_jmp_dead(canon, codeLen, hasTry, p + 2u, a2) &&
                                    (a2 == la || jit_reg_is_dead_at(canon, codeLen, hasTry, p + 2u, la))) {
                                    int seen = 0;
                                    for (uint32_t u = 0; u < numUpvalHoist; u++) {
                                        if (upvalIdxList[u] == (uint8_t)lb && upvalIsCellList[u] == 0u) { seen = 1; break; }
                                    }
                                    if (!seen && numUpvalHoist < JIT_MAX_HOIST_UPVALS) {
                                        upvalIdxList[numUpvalHoist] = (uint8_t)lb;
                                        upvalIsCellList[numUpvalHoist] = 0u;
                                        numUpvalHoist++;
                                    }
                                    uint32_t other = (c2 == la) ? b2 : c2;
                                    useScore[other] += 2;
                                    p += 3u;
                                    continue;
                                }
                            }

                            /* Fused LOAD_INT/LOAD_CONST + CMP + JMP_FALSE/TRUE (skip both temp regs!) */
                            if ((lop == CH_OP_LOAD_INT || lop == CH_OP_LOAD_CONST) &&
                                p + 2u <= backPc && !isTarget[p + 1u] && !isTarget[p + 2u]) {
                                uint32_t w2 = canon[p + 1u];
                                uint32_t op2 = w2 & 0xFFu;
                                uint32_t a2 = (w2 >> 8) & 0xFFu;
                                uint32_t b2 = (w2 >> 16) & 0xFFu;
                                uint32_t c2 = (w2 >> 24) & 0xFFu;
                                uint32_t w3 = canon[p + 2u];
                                uint32_t op3 = w3 & 0xFFu;
                                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                                    c2 == la && b2 != la &&
                                    (op3 == CH_OP_JMP_FALSE || op3 == CH_OP_JMP_TRUE) &&
                                    ((w3 >> 8) & 0xFFu) == a2 &&
                                    jit_cmp_jmp_dead(canon, codeLen, hasTry, p + 2u, a2) &&
                                    (a2 == la || jit_reg_is_dead_at(canon, codeLen, hasTry, p + 2u, la))) {
                                    if (lop == CH_OP_LOAD_CONST) {
                                        if (fm->consts == NULL) {
                                            hasNonIntConst = 1;
                                        } else {
                                            double cd = fm->consts[lbx];
                                            uint64_t cb = 0; memcpy(&cb, &cd, 8);
                                            if (cb == UINT64_C(0x8000000000000000) ||
                                                !(cd >= -4503599627370495.0 && cd <= 4503599627370495.0) ||
                                                (double)(int64_t)cd != cd) {
                                                hasNonIntConst = 1;
                                            }
                                        }
                                    }
                                    useScore[b2] += 2;
                                    p += 3u;
                                    continue;
                                }
                            }

                            /* Fused LOAD_INT + ALU (skip temp imm reg!) */
                            if (lop == CH_OP_LOAD_INT && p + 1u <= backPc && !isTarget[p + 1u]) {
                                uint32_t w2 = canon[p + 1u];
                                uint32_t op2 = w2 & 0xFFu;
                                uint32_t a2 = (w2 >> 8) & 0xFFu;
                                uint32_t b2 = (w2 >> 16) & 0xFFu;
                                uint32_t c2 = (w2 >> 24) & 0xFFu;
                                if (c2 == la && b2 != la &&
                                    (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                                    (a2 == la || jit_reg_is_dead_at(canon, codeLen, hasTry, p + 2u, la))) {
                                    if (op2 >= CH_OP_BIT_AND && op2 <= CH_OP_USHR) hasBitwise = 1;
                                    useScore[b2] += 2;
                                    written[a2] = 1; useScore[a2] += 2;
                                    p += 2u;
                                    continue;
                                }
                            }

                            /* Fused CMP + JMP_FALSE/TRUE (skip bool temp reg!) */
                            if (lop >= CH_OP_LT && lop <= CH_OP_STRICT_NEQ &&
                                p + 1u <= backPc && !isTarget[p + 1u] &&
                                ((canon[p + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[p + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                                ((canon[p + 1u] >> 8) & 0xFFu) == la &&
                                jit_cmp_jmp_dead(canon, codeLen, hasTry, p + 1u, la)) {
                                useScore[lb] += 2; useScore[lc] += 2;
                                p += 2u;
                                continue;
                            }

                            switch (lop) {
                                case CH_OP_NOP: break;
                                case CH_OP_LOAD_INT:
                                    written[la] = 1; useScore[la]++;
                                    break;
                                case CH_OP_LOAD_CONST: {
                                    if (fm->consts == NULL) {
                                        hasNonIntConst = 1;
                                    } else {
                                        double cd = fm->consts[lbx];
                                        uint64_t cb = 0; memcpy(&cb, &cd, 8);
                                        if (cb == UINT64_C(0x8000000000000000) ||
                                            !(cd >= -4503599627370495.0 && cd <= 4503599627370495.0) ||
                                            (double)(int64_t)cd != cd) {
                                            hasNonIntConst = 1;
                                        }
                                    }
                                    written[la] = 1; useScore[la]++;
                                    break;
                                }
                                case CH_OP_MOVE:
                                    useScore[lb]++; written[la] = 1; useScore[la]++;
                                    break;
                                case CH_OP_DIV:
                                    hasDiv = 1;
                                    /* fallthrough */
                                case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL:
                                    useScore[lb] += 2; useScore[lc] += 2;
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
                                case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
                                    hasBitwise = 1;
                                    useScore[lb] += 2; useScore[lc] += 2;
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                case CH_OP_BIT_NOT:
                                    hasBitwise = 1;
                                    /* fallthrough */
                                case CH_OP_NEG:
                                    useScore[lb] += 2; written[la] = 1; useScore[la] += 2;
                                    break;
                                case CH_OP_INC_REG: case CH_OP_DEC_REG:
                                    written[la] = 1; useScore[la] += 4;
                                    break;
                                case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
                                case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
                                    useScore[lb] += 2; useScore[lc] += 2;
                                    nonNumReg[la] = 1;
                                    written[la] = 1;
                                    break;
                                case CH_OP_JMP: break;
                                case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE:
                                    nonNumReg[la] = 1;
                                    break;
                                case CH_OP_GET_LENGTH:
                                    usesGetLength = 1;
                                    isArrReg[lb] = 1; nonNumReg[lb] = 1;
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                case CH_OP_GET_ELEM:
                                    hasElemOp = 1;
                                    isArrReg[lb] = 1; nonNumReg[lb] = 1;
                                    useScore[lc] += 2;
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                case CH_OP_SET_ELEM:
                                    hasElemOp = 1;
                                    isArrReg[la] = 1; nonNumReg[la] = 1; arrWritten[la] = 1;
                                    useScore[lb] += 2; useScore[lc] += 2;
                                    break;
                                case CH_OP_GET_UPVAL: {
                                    int seen = 0;
                                    for (uint32_t u = 0; u < numUpvalHoist; u++) {
                                        if (upvalIdxList[u] == (uint8_t)lb && upvalIsCellList[u] == 0u) { seen = 1; break; }
                                    }
                                    if (!seen && numUpvalHoist < JIT_MAX_HOIST_UPVALS) {
                                        upvalIdxList[numUpvalHoist] = (uint8_t)lb;
                                        upvalIsCellList[numUpvalHoist] = 0u;
                                        numUpvalHoist++;
                                    }
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                }
                                case CH_OP_LOAD_CELL:
                                    nonNumReg[lb] = 1;
                                    written[la] = 1; useScore[la] += 2;
                                    break;
                                default:
                                    ok = 0;
                                    break;
                            }
                            if (!ok) break;
                            p += jit_insn_words(lw);
                        }
                    }

                    if (ok) {
                        JitLoopInfo info;
                        memset(&info, 0, sizeof(info));
                        info.hdrPc = hdrPc;
                        info.backPc = backPc;
                        info.usesGetLength = (uint8_t)usesGetLength;
                        for (uint32_t r = 0; r < 256u; r++) {
                            info.regToD[r] = -1;
                            info.regToArr[r] = -1;
                        }
                        /* Collect invariant array regs (up to 4) */
                        for (uint32_t r = 0; r < 256u; r++) {
                            if (isArrReg[r] && !written[r] && info.numArrs < JIT_MAX_HOIST_ARRS) {
                                info.regToArr[r] = (int8_t)info.numArrs;
                                info.arrRegs[info.numArrs] = (uint8_t)r;
                                info.arrWritten[info.numArrs] = arrWritten[r];
                                info.numArrs++;
                            }
                        }
                        /* Classify Tier A (exact int64_t) vs Tier B (Dual-Domain double + GP int64):
                         * Use Tier A when no DIV/non-int const, <= 2 arrays, and loop uses bitwise,
                         * GET_LENGTH, or pure scalar math (m-loop, j7-u8-16m, Crypto am3/am4). */
                        int wantInt = (!hasDiv && !hasNonIntConst && info.numArrs <= 2u &&
                                       (hasBitwise || usesGetLength || !hasElemOp)) ? 1 : 0;
                        info.isIntLoop = (uint8_t)wantInt;
                        if (wantInt) {
                            uint32_t poolSize = JIT_MAX_INT_PROMO;
                            uint32_t maxUpv = (poolSize > 6u) ? (poolSize - 6u) : 0u;
                            if (maxUpv > numUpvalHoist) maxUpv = numUpvalHoist;
                            for (uint32_t u = 0; u < maxUpv; u++) {
                                uint32_t idx = poolSize - 1u - u;
                                info.upvals[u].upvalIdx = upvalIdxList[u];
                                info.upvals[u].isCell = upvalIsCellList[u];
                                info.upvals[u].hwReg = kJitIntPromoRegs[idx];
                            }
                            info.numUpvals = maxUpv;
                            uint32_t maxPromo = poolSize - maxUpv;
                            if (maxPromo > JIT_MAX_PROMO_REGS) maxPromo = JIT_MAX_PROMO_REGS;
                            for (uint32_t slot = 0; slot < maxPromo; slot++) {
                                uint32_t bestR = 256u;
                                uint16_t bestS = 0;
                                for (uint32_t r = 0; r < 256u; r++) {
                                    if (nonNumReg[r] || info.regToD[r] >= 0) continue;
                                    if (useScore[r] > bestS) {
                                        bestS = useScore[r];
                                        bestR = r;
                                    }
                                }
                                if (bestR >= 256u) break;
                                info.regToD[bestR] = (int8_t)kJitIntPromoRegs[slot];
                                info.promoRegs[slot] = (uint8_t)bestR;
                                info.promoLiveIn[slot] = (uint8_t)!jit_reg_is_dead_at(canon, codeLen, hasTry, hdrPc, bestR);
                                info.promoDirty[slot] = written[bestR];
                                info.numPromo++;
                            }
                        } else {
                            /* Dual-Domain Tier B: fixed-point classify pure integer index/counter/upval regs
                             * into free GP int64 regs (tagged with JIT_INT_FP_TAG), keeping floats in FP regs! */
                            uint8_t isIntCand[256];
                            uint16_t intUse[256];
                            uint16_t fltUse[256];
                            uint16_t upvIntUse[JIT_MAX_HOIST_UPVALS];
                            uint16_t upvFltUse[JIT_MAX_HOIST_UPVALS];
                            memset(intUse, 0, sizeof(intUse));
                            memset(fltUse, 0, sizeof(fltUse));
                            memset(upvIntUse, 0, sizeof(upvIntUse));
                            memset(upvFltUse, 0, sizeof(upvFltUse));
                            for (uint32_t r = 0; r < 256u; r++) {
                                isIntCand[r] = (!nonNumReg[r] && useScore[r] > 0u) ? 1u : 0u;
                            }
                            for (int pass = 0; pass < 6; pass++) {
                                int changed = 0;
                                uint32_t q = hdrPc;
                                while (q <= backPc) {
                                    uint32_t qw = canon[q];
                                    uint32_t qop = qw & 0xFFu;
                                    uint32_t qa = (qw >> 8) & 0xFFu;
                                    uint32_t qb = (qw >> 16) & 0xFFu;
                                    uint32_t qc = (qw >> 24) & 0xFFu;
                                    uint32_t qbx = qw >> 16;
                                    if (qop == CH_OP_DIV || qop == CH_OP_GET_ELEM) {
                                        if (isIntCand[qa]) { isIntCand[qa] = 0; changed = 1; }
                                    } else if (qop == CH_OP_LOAD_CONST) {
                                        if (!jit_is_exact_int_const(fm, qbx, NULL)) {
                                            if (isIntCand[qa]) { isIntCand[qa] = 0; changed = 1; }
                                        }
                                    } else if (qop == CH_OP_MOVE || qop == CH_OP_NEG) {
                                        if (!isIntCand[qb] && isIntCand[qa]) { isIntCand[qa] = 0; changed = 1; }
                                    } else if (qop == CH_OP_ADD || qop == CH_OP_SUB || qop == CH_OP_MUL) {
                                        if ((!isIntCand[qb] || !isIntCand[qc]) && isIntCand[qa]) {
                                            isIntCand[qa] = 0; changed = 1;
                                        }
                                    }
                                    q += jit_insn_words(qw);
                                }
                                if (!changed) break;
                            }
                            /* Score integer vs float usage per register and hoisted upval:
                             * Seed intUse ONLY from definitive integer anchors (array index, INC/DEC, BIT_*, GET_LENGTH),
                             * then demand-propagate backward through MOVE / ADD / SUB / MUL / CMP / GET_UPVAL so float
                             * live-in invariants (e.g. `f = 0.5; t = f + 1; a[i] = t * 2.5`) never get promoted to GP! */
                            {
                                uint32_t q = hdrPc;
                                while (q <= backPc) {
                                    uint32_t qw = canon[q];
                                    uint32_t qop = qw & 0xFFu;
                                    uint32_t qa = (qw >> 8) & 0xFFu;
                                    uint32_t qb = (qw >> 16) & 0xFFu;
                                    uint32_t qc = (qw >> 24) & 0xFFu;
                                    switch (qop) {
                                        case CH_OP_GET_ELEM:
                                            intUse[qc] += 10;
                                            break;
                                        case CH_OP_SET_ELEM:
                                            intUse[qb] += 10;
                                            fltUse[qc] += 4;
                                            break;
                                        case CH_OP_INC_REG: case CH_OP_DEC_REG:
                                            intUse[qa] += 8;
                                            break;
                                        case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
                                        case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
                                        case CH_OP_BIT_NOT: case CH_OP_GET_LENGTH:
                                            intUse[qa] += 6;
                                            break;
                                        case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL:
                                            if (!(isIntCand[qa] && isIntCand[qb] && isIntCand[qc])) {
                                                fltUse[qb] += 4; fltUse[qc] += 4;
                                            }
                                            break;
                                        case CH_OP_DIV:
                                            fltUse[qb] += 4; fltUse[qc] += 4;
                                            break;
                                        case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
                                        case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
                                            if (!isIntCand[qb] || !isIntCand[qc]) {
                                                fltUse[qb] += 2; fltUse[qc] += 2;
                                            }
                                            break;
                                        default: break;
                                    }
                                    q += jit_insn_words(qw);
                                }
                                /* Demand-propagate intUse backward through MOVE, int-only ADD/SUB/MUL, and CMP */
                                for (int pass = 0; pass < 4; pass++) {
                                    uint32_t qp = hdrPc;
                                    while (qp <= backPc) {
                                        uint32_t qw = canon[qp];
                                        uint32_t qop = qw & 0xFFu;
                                        uint32_t qa = (qw >> 8) & 0xFFu;
                                        uint32_t qb = (qw >> 16) & 0xFFu;
                                        uint32_t qc = (qw >> 24) & 0xFFu;
                                        if (qop == CH_OP_MOVE) {
                                            if (isIntCand[qa] && isIntCand[qb] && intUse[qa] > fltUse[qa] && intUse[qb] < intUse[qa]) {
                                                intUse[qb] += 4;
                                            }
                                        } else if (qop == CH_OP_ADD || qop == CH_OP_SUB || qop == CH_OP_MUL) {
                                            if (isIntCand[qa] && isIntCand[qb] && isIntCand[qc] && intUse[qa] > fltUse[qa]) {
                                                if (intUse[qb] == 0u) intUse[qb] += 4;
                                                if (intUse[qc] == 0u) intUse[qc] += 4;
                                            }
                                        } else if (qop >= CH_OP_LT && qop <= CH_OP_STRICT_NEQ) {
                                            if (isIntCand[qb] && isIntCand[qc]) {
                                                if (intUse[qb] > fltUse[qb] && intUse[qc] == 0u) intUse[qc] += 4;
                                                if (intUse[qc] > fltUse[qc] && intUse[qb] == 0u) intUse[qb] += 4;
                                            }
                                        }
                                        qp += jit_insn_words(qw);
                                    }
                                }
                                /* Score hoisted upvals from fused CMP + JMP and from their dst registers */
                                {
                                    uint32_t qp = hdrPc;
                                    while (qp <= backPc) {
                                        uint32_t qw = canon[qp];
                                        if ((qw & 0xFFu) == CH_OP_GET_UPVAL) {
                                            uint32_t qa = (qw >> 8) & 0xFFu;
                                            uint32_t qb = (qw >> 16) & 0xFFu;
                                            if (qp + 1u <= backPc && !isTarget[qp + 1u] &&
                                                (canon[qp + 1u] & 0xFFu) == CH_OP_LOAD_CELL &&
                                                ((canon[qp + 1u] >> 16) & 0xFFu) == qa) {
                                                uint32_t dst = (canon[qp + 1u] >> 8) & 0xFFu;
                                                int ui = -1;
                                                for (uint32_t u = 0; u < numUpvalHoist; u++) {
                                                    if (upvalIdxList[u] == (uint8_t)qb && upvalIsCellList[u] == 1u) { ui = (int)u; break; }
                                                }
                                                if (qp + 3u <= backPc && !isTarget[qp + 2u] && !isTarget[qp + 3u]) {
                                                    uint32_t w3 = canon[qp + 2u];
                                                    uint32_t op3 = w3 & 0xFFu;
                                                    uint32_t a3 = (w3 >> 8) & 0xFFu;
                                                    uint32_t b3 = (w3 >> 16) & 0xFFu;
                                                    uint32_t c3 = (w3 >> 24) & 0xFFu;
                                                    uint32_t w4 = canon[qp + 3u];
                                                    uint32_t op4 = w4 & 0xFFu;
                                                    if (op3 >= CH_OP_LT && op3 <= CH_OP_STRICT_NEQ &&
                                                        ((c3 == dst && b3 != dst) || (b3 == dst && c3 != dst)) &&
                                                        (op4 == CH_OP_JMP_FALSE || op4 == CH_OP_JMP_TRUE) &&
                                                        ((w4 >> 8) & 0xFFu) == a3 &&
                                                        jit_cmp_jmp_dead(canon, codeLen, hasTry, qp + 3u, a3) &&
                                                        (a3 == dst || jit_reg_is_dead_at(canon, codeLen, hasTry, qp + 3u, dst))) {
                                                        uint32_t other = (c3 == dst) ? b3 : c3;
                                                        if (ui >= 0) {
                                                            if (isIntCand[other] && intUse[other] > fltUse[other]) upvIntUse[ui] += 6;
                                                            else upvFltUse[ui] += 4;
                                                        }
                                                        qp += 4u;
                                                        continue;
                                                    }
                                                }
                                                if (ui >= 0) {
                                                    upvIntUse[ui] += intUse[dst];
                                                    upvFltUse[ui] += fltUse[dst];
                                                }
                                                qp += 2u;
                                                continue;
                                            }
                                            int ui = -1;
                                            for (uint32_t u = 0; u < numUpvalHoist; u++) {
                                                if (upvalIdxList[u] == (uint8_t)qb && upvalIsCellList[u] == 0u) { ui = (int)u; break; }
                                            }
                                            if (qp + 2u <= backPc && !isTarget[qp + 1u] && !isTarget[qp + 2u]) {
                                                uint32_t w2 = canon[qp + 1u];
                                                uint32_t op2 = w2 & 0xFFu;
                                                uint32_t a2 = (w2 >> 8) & 0xFFu;
                                                uint32_t b2 = (w2 >> 16) & 0xFFu;
                                                uint32_t c2 = (w2 >> 24) & 0xFFu;
                                                uint32_t w3 = canon[qp + 2u];
                                                uint32_t op3 = w3 & 0xFFu;
                                                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                                                    ((c2 == qa && b2 != qa) || (b2 == qa && c2 != qa)) &&
                                                    (op3 == CH_OP_JMP_FALSE || op3 == CH_OP_JMP_TRUE) &&
                                                    ((w3 >> 8) & 0xFFu) == a2 &&
                                                    jit_cmp_jmp_dead(canon, codeLen, hasTry, qp + 2u, a2) &&
                                                    (a2 == qa || jit_reg_is_dead_at(canon, codeLen, hasTry, qp + 2u, qa))) {
                                                    uint32_t other = (c2 == qa) ? b2 : c2;
                                                    if (ui >= 0) {
                                                        if (isIntCand[other] && intUse[other] > fltUse[other]) upvIntUse[ui] += 6;
                                                        else upvFltUse[ui] += 4;
                                                    }
                                                    qp += 3u;
                                                    continue;
                                                }
                                            }
                                            if (ui >= 0) {
                                                upvIntUse[ui] += intUse[qa];
                                                upvFltUse[ui] += fltUse[qa];
                                            }
                                        }
                                        qp += jit_insn_words(qw);
                                    }
                                }
                            }

                            /* Allocate Dual-Domain Tier B pools:
                             *   1) Free GP int64 pool (5..9 regs depending on numArrs)
                             *   2) FP double pool (19..21 regs depending on usesGetLength) */
                            const uint8_t *gpPool = (info.numArrs <= 2u) ? kJitTbGpArr2
                                                  : (info.numArrs == 3u) ? kJitTbGpArr3
                                                                         : kJitTbGpArr4;
                            uint32_t gpCap = (info.numArrs <= 2u) ? 9u
                                           : (info.numArrs == 3u) ? 7u : 5u;
                            uint32_t gpUsed = 0u;
                            uint32_t fpCap = usesGetLength ? 19u : 21u;
                            uint32_t fpUpvUsed = 0u;

                            /* Hoist upvals: integer-used upvals go to top of GP pool (if room >= 2 for locals),
                             * float-used upvals go to top of FP pool. */
                            uint32_t maxUpv = numUpvalHoist;
                            if (maxUpv > JIT_MAX_HOIST_UPVALS) maxUpv = JIT_MAX_HOIST_UPVALS;
                            for (uint32_t u = 0; u < maxUpv; u++) {
                                info.upvals[u].upvalIdx = upvalIdxList[u];
                                info.upvals[u].isCell = upvalIsCellList[u];
                                if (upvIntUse[u] > upvFltUse[u] && gpCap - gpUsed > 2u) {
                                    uint32_t gpIdx = gpCap - 1u - gpUsed;
                                    gpUsed++;
                                    info.upvals[u].hwReg = (uint8_t)(JIT_INT_FP_TAG | gpPool[gpIdx]);
                                } else {
                                    uint32_t fpIdx = fpCap - 1u - fpUpvUsed;
                                    fpUpvUsed++;
                                    info.upvals[u].hwReg = kJitDblPromoRegs[fpIdx];
                                }
                            }
                            info.numUpvals = maxUpv;

                            /* 1) Assign highest-priority pure integer locals to remaining GP int64 regs */
                            uint32_t gpLocCap = gpCap - gpUsed;
                            for (uint32_t gSlot = 0; gSlot < gpLocCap && info.numPromo < JIT_MAX_PROMO_REGS; gSlot++) {
                                uint32_t bestR = 256u;
                                uint16_t bestS = 0;
                                for (uint32_t r = 0; r < 256u; r++) {
                                    if (nonNumReg[r] || info.regToD[r] >= 0 || !isIntCand[r]) continue;
                                    if (intUse[r] <= fltUse[r] || intUse[r] == 0u) continue;
                                    if (intUse[r] > bestS) {
                                        bestS = intUse[r];
                                        bestR = r;
                                    }
                                }
                                if (bestR >= 256u) break;
                                uint32_t slot = info.numPromo++;
                                info.regToD[bestR] = (int8_t)(JIT_INT_FP_TAG | gpPool[gSlot]);
                                info.promoRegs[slot] = (uint8_t)bestR;
                                info.promoLiveIn[slot] = (uint8_t)!jit_reg_is_dead_at(canon, codeLen, hasTry, hdrPc, bestR);
                                info.promoDirty[slot] = written[bestR];
                            }

                            /* 2) Assign remaining numeric locals to FP double regs */
                            uint32_t fpLocCap = fpCap - fpUpvUsed;
                            for (uint32_t fSlot = 0; fSlot < fpLocCap && info.numPromo < JIT_MAX_PROMO_REGS; fSlot++) {
                                uint32_t bestR = 256u;
                                uint16_t bestS = 0;
                                for (uint32_t r = 0; r < 256u; r++) {
                                    if (nonNumReg[r] || info.regToD[r] >= 0) continue;
                                    if (useScore[r] > bestS) {
                                        bestS = useScore[r];
                                        bestR = r;
                                    }
                                }
                                if (bestR >= 256u) break;
                                uint32_t slot = info.numPromo++;
                                info.regToD[bestR] = (int8_t)kJitDblPromoRegs[fSlot];
                                info.promoRegs[slot] = (uint8_t)bestR;
                                info.promoLiveIn[slot] = (uint8_t)!jit_reg_is_dead_at(canon, codeLen, hasTry, hdrPc, bestR);
                                info.promoDirty[slot] = written[bestR];
                            }
                        }
                        if (info.numPromo >= 2u || info.numArrs >= 1u) {
                            outLoops[count++] = info;
                        }
                    }
                }
            }
        }
        backPc += jit_insn_words(w);
    }
    return count;
}

static void jit_emit_backedge_fuel(JitCtx *jc, JitBuf *b) {
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    uint32_t coldIdx = jc->coldB.len;
    uint32_t brFuel = e_cbnz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brFuel, FIX_BC19, TGT_COLD, coldIdx);

    e_mov64(&jc->coldB, 0, R_VM);
    e_call_helper(&jc->coldB, (uint32_t)offsetof(ChJitHelpers, fuelTick));
    uint32_t brOk = e_cbz32_raw(&jc->coldB, 0, 0);
    uint32_t brBudget = e_b_raw(&jc->coldB, 0);
    jc_add_fixup(jc, 1, brBudget, FIX_B26, TGT_RET_EPIL, 0);
    patch_b19_local(&jc->coldB, brOk, jc->coldB.len);
    uint32_t brBack = e_b_raw(&jc->coldB, 0);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
}

static uint32_t jit_fcmp_true_cond(uint32_t op) {
    switch (op) {
        case CH_OP_LT:         return A64_MI;
        case CH_OP_LE:         return A64_LS;
        case CH_OP_GT:         return A64_GT;
        case CH_OP_GE:         return A64_GE;
        case CH_OP_EQ:
        case CH_OP_STRICT_EQ:  return A64_EQ;
        case CH_OP_NEQ:
        case CH_OP_STRICT_NEQ: return A64_NE;
        default:               return A64_EQ;
    }
}
static uint32_t jit_fcmp_false_cond(uint32_t op) {
    switch (op) {
        case CH_OP_LT:         return A64_PL;
        case CH_OP_LE:         return A64_HI;
        case CH_OP_GT:         return A64_LE;
        case CH_OP_GE:         return A64_LT;
        case CH_OP_EQ:
        case CH_OP_STRICT_EQ:  return A64_NE;
        case CH_OP_NEQ:
        case CH_OP_STRICT_NEQ: return A64_EQ;
        default:               return A64_NE;
    }
}
static uint32_t jit_icmp_true_cond(uint32_t op) {
    switch (op) {
        case CH_OP_LT:         return A64_LT;
        case CH_OP_LE:         return A64_LE;
        case CH_OP_GT:         return A64_GT;
        case CH_OP_GE:         return A64_GE;
        case CH_OP_EQ:
        case CH_OP_STRICT_EQ:  return A64_EQ;
        case CH_OP_NEQ:
        case CH_OP_STRICT_NEQ: return A64_NE;
        default:               return A64_EQ;
    }
}
static uint32_t jit_icmp_false_cond(uint32_t op) {
    return jit_icmp_true_cond(op) ^ 1u;
}

/* Emit preheader array guard. Uses only scratches x0, x9, x10, x11 (plus output regs).
 * If dLen != 0xFF, also converts rLen -> dLen via ucvtf. */
static void jit_loop_guard_arr(
    JitBuf *b, uint32_t arrReg, uint8_t needWrite,
    uint32_t rPtr, uint32_t rLen, uint32_t rKind, uint32_t dLen,
    uint32_t *failBr, uint32_t *failCount
) {
    #define ADD_FAIL(br) do { failBr[(*failCount)++] = (br); } while (0)
    e_load_reg(b, 0, arrReg);
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 10);
    ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    e_add64_uxtw(b, 10, R_CAGE, 0, 0); /* cellPtr */
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 9, CH_CELL_ARRAY);
    uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);

    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x80(b, 9); /* CH_FLAG_ARRAY_HAS_PROPS */
    ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    if (needWrite) {
        e_tst32_0x30(b, 9); /* CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN */
        ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    }
    e_ldr32(b, rLen, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* arr.len */
    e_ldr32(b, 11, 10, (uint32_t)offsetof(ChArrayCell, storage));
    ADD_FAIL(e_cbz32_raw(b, 11, 0));
    e_add64_uxtw(b, 11, R_CAGE, 11, 0); /* storPtr */
    e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux)); /* elemKind */
    uint32_t brIsSv = e_cbnz32_raw(b, 9, 0);

    /* PACKED_DOUBLE (0) */
    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChDoubleArrayCell, len));
    e_cmp32(b, 9, rLen);
    ADD_FAIL(e_bcond_raw(b, A64_LO, 0));
    e_add64_imm(b, rPtr, 11, (uint32_t)sizeof(ChDoubleArrayCell));
    e_movz32(b, rKind, JIT_AKIND_PACKED_DOUBLE, 0);
    uint32_t brOk1 = e_b_raw(b, 0);

    /* PACKED_SV (4) */
    patch_b19_local(b, brIsSv, b->len);
    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChSmallValueArrayCell, len));
    e_cmp32(b, 9, rLen);
    ADD_FAIL(e_bcond_raw(b, A64_LO, 0));
    e_add64_imm(b, rPtr, 11, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_movz32(b, rKind, JIT_AKIND_PACKED_SV, 0);
    uint32_t brOk2 = e_b_raw(b, 0);

    /* CH_CELL_TYPED_ARRAY */
    patch_b19_local(b, brNotArr, b->len);
    e_cmp32_imm(b, 9, CH_CELL_TYPED_ARRAY);
    ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9); /* CH_FLAG_TA_HAS_PROPS */
    ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    e_ldr32(b, rLen, 10, (uint32_t)offsetof(ChCellHeader, extra));
    e_ldr32(b, 11, 10, (uint32_t)offsetof(ChTypedArrayCell, buffer));
    ADD_FAIL(e_cbz32_raw(b, 11, 0));
    e_add64_uxtw(b, 11, R_CAGE, 11, 0); /* abPtr */
    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0xC0(b, 9);
    ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    if (needWrite) {
        e_ldr16(b, 9, 11, (uint32_t)offsetof(ChCellHeader, aux));
        e_tst32_0x02(b, 9);
        ADD_FAIL(e_bcond_raw(b, A64_NE, 0));
    }
    e_ldr64(b, rPtr, 11, (uint32_t)offsetof(ChArrayBufferCell, data));
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChTypedArrayCell, byteOffset));
    e_add64_uxtw(b, rPtr, rPtr, 9, 0);
    e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
    e_cmp32_imm(b, 9, CH_TA_FLOAT64);
    ADD_FAIL(e_bcond_raw(b, A64_HI, 0));
    e_add32_imm(b, rKind, 9, 1);

    patch_b26_local(b, brOk1, b->len);
    patch_b26_local(b, brOk2, b->len);
    /* Guard rLen < 2^31 once in preheader so negative int32 indices from FJCVTZS always fail unsigned cmp! */
    e_cmp32(b, rLen, R_ZR);
    ADD_FAIL(e_bcond_raw(b, A64_LT, 0));
    if (dLen != 0xFFu) e_ucvtf_d_w(b, dLen, rLen);
    #undef ADD_FAIL
}

static inline int jit_find_hoist_upval(const JitLoopInfo *L, uint32_t upvalIdx, uint8_t isCell) {
    for (uint32_t u = 0; u < L->numUpvals; u++) {
        if (L->upvals[u].upvalIdx == (uint8_t)upvalIdx && L->upvals[u].isCell == isCell) {
            return (int)L->upvals[u].hwReg;
        }
    }
    return -1;
}

/* -------------------------------------------------------------------------
 * Tier A: Exact int64_t Inner Numeric / Bitwise / Array Loop Emitter
 *
 * Inside Tier A loop body (ZERO C calls; any guard miss bails to generic PC):
 *   x2..x8, x11..x13       = top 10 promoted int64_t regs (GP)
 *   d2..d7, d16..d25       = next 16 promoted int64_t regs (raw 64-bit via fmov, 0 spills!)
 *   x24 = arr0 ptr, w14 = arr0 len, w16 = arr0 kind
 *   x21 = arr1 ptr, w15 = arr1 len, w17 = arr1 kind
 *   Scratches ONLY: x0, x1, x9, x10, d0, d1!
 *   Invariant: every promoted int64_t reg is ALWAYS in [-2^52, 2^52 - 1] (exact IEEE-754 double)
 *              and never -0.0; arithmetic checks range into x0 BEFORE mutating destination!
 * ------------------------------------------------------------------------- */

#define JIT_INT52_LIM ((int64_t)1 << 52)

static void jit_int_spill_all(JitBuf *b, const JitLoopInfo *L) {
    for (uint32_t i = 0; i < L->numPromo; i++) {
        if (L->promoDirty[i]) {
            uint32_t hw = (uint32_t)L->regToD[L->promoRegs[i]];
            if ((hw & JIT_INT_FP_TAG) != 0u) {
                e_fmov_x_d(b, 9, hw & 31u);
                e_scvtf_d_x(b, 0, 9);
            } else {
                e_scvtf_d_x(b, 0, hw);
            }
            e_strd(b, 0, R_REGS, (uint32_t)L->promoRegs[i] * 8u);
        }
    }
}

/* Check regX is within [-2^52, 2^52 - 1] (exact IEEE-754 double). Clobbers x9. */
static void jit_int_check_52_stream(JitCtx *jc, JitBuf *b, uint32_t stream, uint32_t regX, uint32_t bailColdIdx) {
    e_eor64_asr63(b, 9, regX);
    e_lsr64(b, 9, 9, 52);
    uint32_t br = e_cbnz64_raw(b, 9, 0);
    jc_add_fixup(jc, stream, br, FIX_BC19, TGT_COLD, bailColdIdx);
}
static inline void jit_int_check_52(JitCtx *jc, JitBuf *b, uint32_t regX, uint32_t bailColdIdx) {
    jit_int_check_52_stream(jc, b, 0u, regX, bailColdIdx);
}

/* Convert boxed JSValue in srcX to exact int64_t in dstX (rejecting non-num, -0.0, non-int, |x| >= 2^52).
 * Clobbers x9, d0, d1. Preserves all other regs (including x0 when srcX != 0 && dstX != 0). */
static void jit_int_unbox_reg_stream(JitCtx *jc, JitBuf *b, uint32_t stream, uint32_t srcX, uint32_t dstX, uint32_t bailColdIdx) {
    e_cmp64(b, srcX, R_TAGBASE);
    uint32_t brTag = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, stream, brTag, FIX_BC19, TGT_COLD, bailColdIdx);
    e_movz64(b, 9, 0x8000u, 3); /* -0.0 bits */
    e_cmp64(b, srcX, 9);
    uint32_t brNegZ = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, stream, brNegZ, FIX_BC19, TGT_COLD, bailColdIdx);
    e_fmov_d_x(b, 0, srcX);
    e_fcvtzs_x_d(b, dstX, 0);
    e_scvtf_d_x(b, 1, dstX);
    e_fcmp(b, 0, 1);
    uint32_t brNonInt = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, stream, brNonInt, FIX_BC19, TGT_COLD, bailColdIdx);
    jit_int_check_52_stream(jc, b, stream, dstX, bailColdIdx);
}
static inline void jit_int_unbox_reg(JitCtx *jc, JitBuf *b, uint32_t srcX, uint32_t dstX, uint32_t bailColdIdx) {
    jit_int_unbox_reg_stream(jc, b, 0u, srcX, dstX, bailColdIdx);
}
static inline void jit_int_unbox_x0(JitCtx *jc, JitBuf *b, uint32_t dstX, uint32_t bailColdIdx) {
    jit_int_unbox_reg_stream(jc, b, 0u, 0u, dstX, bailColdIdx);
}

/* Fast 6-instruction ARMv8.3 FJCVTZS exact-int32 preheader unbox (rejects non-num, -0.0,
 * NaN, Inf, fractional, out-of-int32). Sign-extends into 64-bit dstX. Clobbers d0. */
static void jit_int_unbox_preheader(JitBuf *b, uint32_t dstX, uint32_t *failBr, uint32_t *failCount) {
    e_cmp64(b, 0, R_TAGBASE);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_HS, 0);
    e_fmov_d_x(b, 0, 0);
    e_fjcvtzs(b, dstX, 0);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_NE, 0);
    e_sxtw(b, dstX, dstX);
}

static uint32_t jit_int_load(JitCtx *jc, JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t tmpX, uint32_t bailColdIdx) {
    int8_t hw = L->regToD[r];
    if (hw >= 0) {
        if ((hw & JIT_INT_FP_TAG) != 0) {
            e_fmov_x_d(b, tmpX, (uint32_t)hw & 31u);
            return tmpX;
        }
        return (uint32_t)hw;
    }
    e_load_reg(b, tmpX, r);
    jit_int_unbox_reg(jc, b, tmpX, tmpX, bailColdIdx);
    return tmpX;
}

static void jit_int_store(JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t srcX) {
    int8_t hw = L->regToD[r];
    if (hw >= 0) {
        if ((hw & JIT_INT_FP_TAG) != 0) {
            e_fmov_d_x(b, (uint32_t)hw & 31u, srcX);
        } else {
            uint32_t dstX = (uint32_t)hw;
            if (dstX != srcX) e_mov64(b, dstX, srcX);
        }
    } else {
        e_scvtf_d_x(b, 0, srcX);
        e_strd(b, 0, R_REGS, r * 8u);
    }
}

/* Unpack a SmallValue in w9 (SMI inline via sbfx; BOXED_DOUBLE in coldB) into x0; bail on anything else. */
static void jit_int_unpack_sv_w9_to_x0(JitCtx *jc, JitBuf *b, uint32_t bailColdIdx) {
    JitBuf *cb = &jc->coldB;
    uint32_t coldBoxIdx = cb->len;
    e_cmp32_imm(cb, 10, CH_STAG_BOXED_DOUBLE);
    uint32_t brNotBox = e_bcond_raw(cb, A64_NE, 0);
    jc_add_fixup(jc, 1, brNotBox, FIX_BC19, TGT_COLD, bailColdIdx);
    e_and32_not7(cb, 9, 9);
    e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
    e_ldr64(cb, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    jit_int_unbox_reg_stream(jc, cb, 1u, 0u, 0u, bailColdIdx);
    uint32_t brBoxBack = e_b_raw(cb, 0);

    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotSmi, FIX_BC19, TGT_COLD, coldBoxIdx);
    e_sbfx64_smi(b, 0, 9);
    jc_add_fixup(jc, 1, brBoxBack, FIX_B26, TGT_MAIN, b->len);
}

/* Unpack SmallValue in w9 (SMI or BOXED_DOUBLE exact int52) into dstX in preheader; fail -> failBr. */
static void jit_int_unpack_preheader_w9(JitBuf *b, uint32_t dstX, uint32_t *failBr, uint32_t *failCount) {
    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_sbfx64_smi(b, dstX, 9);
    uint32_t brDone = e_b_raw(b, 0);
    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 10, CH_STAG_BOXED_DOUBLE);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_NE, 0);
    e_and32_not7(b, 9, 9);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr64(b, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    jit_int_unbox_preheader(b, dstX, failBr, failCount);
    patch_b26_local(b, brDone, b->len);
}

/* Sound interval helpers for Tier A int64_t overflow / -0.0 / SMI check elision */
static int jit_int_range_add_safe(int64_t lo1, int64_t hi1, int64_t lo2, int64_t hi2, int64_t *oLo, int64_t *oHi) {
    __int128 lo = (__int128)lo1 + (__int128)lo2;
    __int128 hi = (__int128)hi1 + (__int128)hi2;
    if (lo >= -(__int128)JIT_INT52_LIM && hi <= (__int128)(JIT_INT52_LIM - 1)) {
        *oLo = (int64_t)lo; *oHi = (int64_t)hi;
        return 1;
    }
    *oLo = -JIT_INT52_LIM; *oHi = JIT_INT52_LIM - 1;
    return 0;
}
static int jit_int_range_sub_safe(int64_t lo1, int64_t hi1, int64_t lo2, int64_t hi2, int64_t *oLo, int64_t *oHi) {
    __int128 lo = (__int128)lo1 - (__int128)hi2;
    __int128 hi = (__int128)hi1 - (__int128)lo2;
    if (lo >= -(__int128)JIT_INT52_LIM && hi <= (__int128)(JIT_INT52_LIM - 1)) {
        *oLo = (int64_t)lo; *oHi = (int64_t)hi;
        return 1;
    }
    *oLo = -JIT_INT52_LIM; *oHi = JIT_INT52_LIM - 1;
    return 0;
}
static int jit_int_range_mul_safe(
    int64_t lo1, int64_t hi1, int64_t lo2, int64_t hi2,
    int64_t *oLo, int64_t *oHi, int *oNoNegZero
) {
    __int128 p0 = (__int128)lo1 * (__int128)lo2;
    __int128 p1 = (__int128)lo1 * (__int128)hi2;
    __int128 p2 = (__int128)hi1 * (__int128)lo2;
    __int128 p3 = (__int128)hi1 * (__int128)hi2;
    __int128 lo = p0, hi = p0;
    if (p1 < lo) lo = p1;
    if (p1 > hi) hi = p1;
    if (p2 < lo) lo = p2;
    if (p2 > hi) hi = p2;
    if (p3 < lo) lo = p3;
    if (p3 > hi) hi = p3;
    int nonNeg = (lo1 >= 0 && lo2 >= 0);
    int nonZero = ((lo1 > 0 || hi1 < 0) && (lo2 > 0 || hi2 < 0));
    *oNoNegZero = (nonNeg || nonZero) ? 1 : 0;
    if (lo >= -(__int128)JIT_INT52_LIM && hi <= (__int128)(JIT_INT52_LIM - 1)) {
        *oLo = (int64_t)lo; *oHi = (int64_t)hi;
        return 1;
    }
    *oLo = -JIT_INT52_LIM; *oHi = JIT_INT52_LIM - 1;
    return 0;
}
static void jit_int_range_bit_imm(uint32_t op, int64_t lo1, int64_t hi1, uint32_t uimm, int64_t *oLo, int64_t *oHi) {
    if (op == CH_OP_BIT_AND && uimm <= 0x7FFFFFFFu) {
        *oLo = 0; *oHi = (int64_t)uimm;
    } else if (op == CH_OP_SHR) {
        uint32_t sh = uimm & 31u;
        if (sh > 0u) {
            *oLo = -((int64_t)1 << (31u - sh));
            *oHi = ((int64_t)1 << (31u - sh)) - 1;
            if (lo1 >= -2147483648LL && hi1 <= 2147483647LL) {
                uint32_t uLo = (uint32_t)(int32_t)lo1;
                uint32_t uHi = (uint32_t)(int32_t)hi1;
                int64_t sLo = (lo1 >= 0) ? (int64_t)(uLo >> sh) : (int64_t)(int32_t)(~((~uLo) >> sh));
                int64_t sHi = (hi1 >= 0) ? (int64_t)(uHi >> sh) : (int64_t)(int32_t)(~((~uHi) >> sh));
                if (sLo > *oLo) *oLo = sLo;
                if (sHi < *oHi) *oHi = sHi;
            }
        } else {
            *oLo = -2147483648LL; *oHi = 2147483647LL;
        }
    } else if (op == CH_OP_USHR) {
        uint32_t sh = uimm & 31u;
        *oLo = 0;
        *oHi = (sh == 0u) ? 4294967295LL : (((int64_t)1 << (32u - sh)) - 1);
    } else if (op == CH_OP_SHL) {
        uint32_t sh = uimm & 31u;
        if (lo1 >= 0 && hi1 <= (((int64_t)1 << (31u - sh)) - 1)) {
            *oLo = lo1 << sh; *oHi = hi1 << sh;
        } else {
            *oLo = -2147483648LL; *oHi = 2147483647LL;
        }
    } else {
        *oLo = -2147483648LL; *oHi = 2147483647LL;
    }
}

static void jit_emit_int_loop(
    JitCtx *jc, JitBuf *b,
    const JitLoopInfo *L, const ChFuncMeta *fm,
    const uint32_t *canon, const uint8_t *isTarget,
    uint32_t *outGenericFixups, uint32_t *outGenericFixCount
) {
    const uint32_t span = L->backPc - L->hdrPc + 1u;
    uint32_t *specPcOff = (uint32_t *)malloc((size_t)span * 4u);
    uint32_t *bailStubCold = (uint32_t *)malloc((size_t)span * 4u);
    if (!specPcOff || !bailStubCold) { free(specPcOff); free(bailStubCold); return; }
    for (uint32_t i = 0; i < span; i++) { specPcOff[i] = 0xFFFFFFFFu; bailStubCold[i] = 0xFFFFFFFFu; }

    typedef struct { uint32_t srcIdx; uint32_t dstPc; uint8_t kind; } SpecBr;
    SpecBr specBrs[256];
    uint32_t specBrCount = 0;

    uint32_t preFailBr[384];
    uint32_t preFailCount = 0;

    /* Determine which registers are written inside the loop + seed sound pre-loop intervals
     * for straight-line loop-invariant definitions (e.g. xl = x & 0x3fff, xh = x >> 14). */
    uint8_t isLoopWritten[256];
    memset(isLoopWritten, 0, sizeof(isLoopWritten));
    for (uint32_t i = 0; i < L->numPromo; i++) {
        if (L->promoDirty[i]) isLoopWritten[L->promoRegs[i]] = 1;
    }
    for (uint32_t q = L->hdrPc; q <= L->backPc; ) {
        uint32_t qw = canon[q];
        uint32_t qop = qw & 0xFFu;
        uint32_t qa = (qw >> 8) & 0xFFu;
        if (qop != CH_OP_JMP && qop != CH_OP_JMP_FALSE && qop != CH_OP_JMP_TRUE &&
            qop != CH_OP_SET_ELEM && qop != CH_OP_NOP) {
            isLoopWritten[qa] = 1;
        }
        q += jit_insn_words(qw);
    }

    int64_t invMin[256], invMax[256];
    for (uint32_t r = 0; r < 256u; r++) { invMin[r] = -JIT_INT52_LIM; invMax[r] = JIT_INT52_LIM - 1; }
    {
        int64_t pMin[256], pMax[256];
        for (uint32_t r = 0; r < 256u; r++) { pMin[r] = -JIT_INT52_LIM; pMax[r] = JIT_INT52_LIM - 1; }
        uint32_t q = 0;
        while (q < L->hdrPc) {
            if (isTarget[q]) {
                for (uint32_t r = 0; r < 256u; r++) { pMin[r] = -JIT_INT52_LIM; pMax[r] = JIT_INT52_LIM - 1; }
            }
            uint32_t qw = canon[q];
            uint32_t qop = qw & 0xFFu;
            uint32_t qa = (qw >> 8) & 0xFFu;
            uint32_t qb = (qw >> 16) & 0xFFu;
            uint32_t qc = (qw >> 24) & 0xFFu;
            uint32_t qbx = qw >> 16;
            int32_t qsbx = (int32_t)(int16_t)(qw >> 16);
            if (qop == CH_OP_JMP || qop == CH_OP_JMP_FALSE || qop == CH_OP_JMP_TRUE ||
                qop == CH_OP_RET || qop == CH_OP_THROW || qop == CH_OP_ENTER_TRY) {
                for (uint32_t r = 0; r < 256u; r++) { pMin[r] = -JIT_INT52_LIM; pMax[r] = JIT_INT52_LIM - 1; }
            } else if (qop == CH_OP_LOAD_INT) {
                pMin[qa] = pMax[qa] = (int64_t)qsbx;
            } else if (qop == CH_OP_LOAD_CONST && fm->consts != NULL) {
                double cd = fm->consts[qbx];
                if (cd >= -(double)JIT_INT52_LIM && cd <= (double)(JIT_INT52_LIM - 1) && (double)(int64_t)cd == cd) {
                    pMin[qa] = pMax[qa] = (int64_t)cd;
                } else {
                    pMin[qa] = -JIT_INT52_LIM; pMax[qa] = JIT_INT52_LIM - 1;
                }
            } else if (qop == CH_OP_MOVE) {
                pMin[qa] = pMin[qb]; pMax[qa] = pMax[qb];
            } else if (qop == CH_OP_BIT_AND || qop == CH_OP_SHR || qop == CH_OP_USHR || qop == CH_OP_SHL ||
                       qop == CH_OP_BIT_OR || qop == CH_OP_BIT_XOR) {
                if (pMin[qc] == pMax[qc] && pMin[qc] >= 0 && pMin[qc] <= 0x7FFFFFFFLL) {
                    jit_int_range_bit_imm(qop, pMin[qb], pMax[qb], (uint32_t)pMin[qc], &pMin[qa], &pMax[qa]);
                } else if (qop == CH_OP_BIT_AND && pMin[qb] == pMax[qb] && pMin[qb] >= 0 && pMin[qb] <= 0x7FFFFFFFLL) {
                    jit_int_range_bit_imm(qop, pMin[qc], pMax[qc], (uint32_t)pMin[qb], &pMin[qa], &pMax[qa]);
                } else {
                    pMin[qa] = (qop == CH_OP_USHR) ? 0 : -2147483648LL;
                    pMax[qa] = (qop == CH_OP_USHR) ? 4294967295LL : 2147483647LL;
                }
            } else if (qop != CH_OP_SET_PROP && qop != CH_OP_SET_ELEM && qop != CH_OP_SET_GLOBAL &&
                       qop != CH_OP_STORE_CELL && qop != CH_OP_SET_CL_UPVAL && qop != CH_OP_ARRAY_PUSH &&
                       qop != CH_OP_NOP) {
                pMin[qa] = -JIT_INT52_LIM; pMax[qa] = JIT_INT52_LIM - 1;
            }
            q += jit_insn_words(qw);
        }
        for (uint32_t r = 0; r < 256u; r++) {
            if (!isLoopWritten[r]) { invMin[r] = pMin[r]; invMax[r] = pMax[r]; }
        }
    }

    /* Preheader: check !vm->hasFuelLimit ONCE (zero per-iteration fuel check!) */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    preFailBr[preFailCount++] = e_cbnz32_raw(b, 9, 0);

    /* Guard hoisted arrays FIRST because jit_loop_guard_arr scratches x11 (used by promoRegs[7]!). */
    if (L->numArrs >= 1u) {
        jit_loop_guard_arr(b, L->arrRegs[0], L->arrWritten[0], R_ARR0, 14, 16, 0xFFu, preFailBr, &preFailCount);
        e_cmp32_imm(b, 16, JIT_AKIND_FLOAT64);
        preFailBr[preFailCount++] = e_bcond_raw(b, A64_EQ, 0);
    }
    if (L->numArrs >= 2u) {
        jit_loop_guard_arr(b, L->arrRegs[1], L->arrWritten[1], R_ARR1, 15, 17, 0xFFu, preFailBr, &preFailCount);
        e_cmp32_imm(b, 17, JIT_AKIND_FLOAT64);
        preFailBr[preFailCount++] = e_bcond_raw(b, A64_EQ, 0);
    }
    /* Hoist invariant upvals (no STORE_CELL/CALL inside loop -> 100% loop-invariant!) */
    for (uint32_t u = 0; u < L->numUpvals; u++) {
        uint32_t hw = L->upvals[u].hwReg;
        uint32_t dstX = ((hw & JIT_INT_FP_TAG) != 0u) ? 1u : hw;
        e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
        e_add64_uxtw(b, 9, R_CAGE, 9, 0);
        e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + (uint32_t)L->upvals[u].upvalIdx * 4u);
        if (L->upvals[u].isCell) {
            e_and32_7(b, 10, 9);
            e_cmp32_imm(b, 10, CH_STAG_CELL);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_NE, 0);
            e_and32_not7(b, 9, 9);
            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
            e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
            e_cmp32_imm(b, 9, CH_SV_EMPTY);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_EQ, 0);
        }
        jit_int_unpack_preheader_w9(b, dstX, preFailBr, &preFailCount);
        if ((hw & JIT_INT_FP_TAG) != 0u) e_fmov_d_x(b, hw & 31u, dstX);
    }
    for (uint32_t i = 0; i < L->numPromo; i++) {
        uint32_t hw = (uint32_t)L->regToD[L->promoRegs[i]];
        if (L->promoLiveIn[i]) {
            uint32_t dstX = ((hw & JIT_INT_FP_TAG) != 0u) ? 10u : hw;
            e_load_reg(b, 0, L->promoRegs[i]);
            jit_int_unbox_preheader(b, dstX, preFailBr, &preFailCount);
            if ((hw & JIT_INT_FP_TAG) != 0u) e_fmov_d_x(b, hw & 31u, dstX);
        } else {
            if ((hw & JIT_INT_FP_TAG) != 0u) e_fmov_d_x(b, hw & 31u, R_ZR);
            else e_mov64(b, hw, R_ZR);
        }
    }

    #define GET_IBAIL(pcVal) ({ \
        uint32_t _idx = (pcVal) - L->hdrPc; \
        if (bailStubCold[_idx] == 0xFFFFFFFFu) { \
            bailStubCold[_idx] = jc->coldB.len; \
            jit_int_spill_all(&jc->coldB, L); \
            uint32_t _br = e_b_raw(&jc->coldB, 0); \
            if (*outGenericFixCount < 256u) { \
                outGenericFixups[(*outGenericFixCount) * 2u] = _br; \
                outGenericFixups[(*outGenericFixCount) * 2u + 1u] = (pcVal); \
                (*outGenericFixCount)++; \
            } else { jc->fail = 1; } \
        } \
        bailStubCold[_idx]; \
    })

    #define EMIT_IEXIT(cond, exitPc) do { \
        uint32_t _c = jc->coldB.len; \
        jit_int_spill_all(&jc->coldB, L); \
        uint32_t _b = e_b_raw(&jc->coldB, 0); \
        jc_add_fixup(jc, 1, _b, FIX_B26, TGT_PC, (exitPc)); \
        if ((cond) == 0xFFu) { \
            uint32_t _j = e_b_raw(b, 0); \
            jc_add_fixup(jc, 0, _j, FIX_B26, TGT_COLD, _c); \
        } else { \
            uint32_t _j = e_bcond_raw(b, (cond), 0); \
            jc_add_fixup(jc, 0, _j, FIX_BC19, TGT_COLD, _c); \
        } \
    } while (0)

    /* Per-basic-block interval tracking + redundant GET_ELEM / known-in-bounds non-hole cache */
    int64_t rMin[256], rMax[256];
    for (uint32_t r = 0; r < 256u; r++) { rMin[r] = invMin[r]; rMax[r] = invMax[r]; }
    int32_t lastElemArr = -1, lastElemIdx = -1, lastElemAlias = -1, lastElemVal = -1;
    int32_t validArr = -1, validIdx = -1, validAlias = -1;

    #define RESET_BB_STATE() do { \
        for (uint32_t _r = 0; _r < 256u; _r++) { \
            if (isLoopWritten[_r]) { rMin[_r] = -JIT_INT52_LIM; rMax[_r] = JIT_INT52_LIM - 1; } \
            else { rMin[_r] = invMin[_r]; rMax[_r] = invMax[_r]; } \
        } \
        lastElemArr = -1; lastElemIdx = -1; lastElemAlias = -1; lastElemVal = -1; \
        validArr = -1; validIdx = -1; validAlias = -1; \
    } while (0)

    #define ON_REG_WRITE(regW) do { \
        int32_t _rw = (int32_t)(regW); \
        if (_rw == lastElemVal) { lastElemArr = -1; lastElemIdx = -1; lastElemAlias = -1; lastElemVal = -1; } \
        else if (_rw == lastElemIdx) { \
            if (lastElemAlias >= 0) { lastElemIdx = lastElemAlias; lastElemAlias = -1; } \
            else { lastElemArr = -1; lastElemIdx = -1; lastElemVal = -1; } \
        } else if (_rw == lastElemAlias) { lastElemAlias = -1; } \
        if (_rw == validIdx) { \
            if (validAlias >= 0) { validIdx = validAlias; validAlias = -1; } \
            else { validArr = -1; validIdx = -1; } \
        } else if (_rw == validAlias) { validAlias = -1; } \
    } while (0)

    uint32_t p = L->hdrPc;
    while (p <= L->backPc) {
        if (isTarget[p]) RESET_BB_STATE();
        specPcOff[p - L->hdrPc] = b->len;
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        uint32_t rc = (w >> 24) & 0xFFu;
        uint32_t bx = w >> 16;
        int32_t sbx = (int32_t)(int16_t)(w >> 16);

        /* Fused GET_UPVAL + LOAD_CELL (+ optional CMP + JMP_FALSE/TRUE) */
        if (op == CH_OP_GET_UPVAL && p + 1u <= L->backPc && !isTarget[p + 1u] &&
            (canon[p + 1u] & 0xFFu) == CH_OP_LOAD_CELL && ((canon[p + 1u] >> 16) & 0xFFu) == a) {
            uint32_t dst = (canon[p + 1u] >> 8) & 0xFFu;
            if (dst == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a)) {
                int hw = jit_find_hoist_upval(L, rb, 1u);
                if (p + 3u <= L->backPc && !isTarget[p + 2u] && !isTarget[p + 3u]) {
                    uint32_t w3 = canon[p + 2u];
                    uint32_t op3 = w3 & 0xFFu;
                    uint32_t a3 = (w3 >> 8) & 0xFFu;
                    uint32_t b3 = (w3 >> 16) & 0xFFu;
                    uint32_t c3 = (w3 >> 24) & 0xFFu;
                    uint32_t w4 = canon[p + 3u];
                    uint32_t jmpOp = w4 & 0xFFu;
                    if (op3 >= CH_OP_LT && op3 <= CH_OP_STRICT_NEQ &&
                        ((c3 == dst && b3 != dst) || (b3 == dst && c3 != dst)) &&
                        (jmpOp == CH_OP_JMP_FALSE || jmpOp == CH_OP_JMP_TRUE) &&
                        ((w4 >> 8) & 0xFFu) == a3 &&
                        jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 3u, a3) &&
                        (a3 == dst || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 3u, dst))) {
                        int32_t jSbx = (int32_t)(int16_t)(w4 >> 16);
                        uint32_t tgtPc = (uint32_t)((int32_t)(p + 3u) + 1 + jSbx);
                        uint32_t bailIdx = GET_IBAIL(p);
                        uint32_t xUpv = 0u;
                        if (hw >= 0) {
                            if ((hw & JIT_INT_FP_TAG) != 0) { e_fmov_x_d(b, 0, (uint32_t)hw & 31u); xUpv = 0u; }
                            else xUpv = (uint32_t)hw;
                        } else {
                            e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                            e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                            e_and32_7(b, 10, 9);
                            e_cmp32_imm(b, 10, CH_STAG_CELL);
                            uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                            jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                            e_and32_not7(b, 9, 9);
                            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                            e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                            e_cmp32_imm(b, 9, CH_SV_EMPTY);
                            uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                            jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                            jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                            xUpv = 0u;
                        }
                        uint32_t other = (c3 == dst) ? b3 : c3;
                        uint32_t xOther = jit_int_load(jc, b, L, other, 1, bailIdx);
                        if (c3 == dst) e_cmp64(b, xOther, xUpv);
                        else e_cmp64(b, xUpv, xOther);
                        uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op3) : jit_icmp_true_cond(op3);
                        if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_IEXIT(cond, tgtPc);
                        else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                        p += 4u;
                        continue;
                    }
                }
                if (hw >= 0) {
                    if ((hw & JIT_INT_FP_TAG) != 0) {
                        e_fmov_x_d(b, 0, (uint32_t)hw & 31u);
                        jit_int_store(b, L, dst, 0);
                    } else {
                        jit_int_store(b, L, dst, (uint32_t)hw);
                    }
                } else {
                    uint32_t bailIdx = GET_IBAIL(p);
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    e_and32_7(b, 10, 9);
                    e_cmp32_imm(b, 10, CH_STAG_CELL);
                    uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                    e_and32_not7(b, 9, 9);
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                    e_cmp32_imm(b, 9, CH_SV_EMPTY);
                    uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                    jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                    jit_int_store(b, L, dst, 0);
                }
                ON_REG_WRITE(dst);
                rMin[dst] = -JIT_INT52_LIM; rMax[dst] = JIT_INT52_LIM - 1;
                p += 2u;
                continue;
            }
        }

        /* Fused GET_UPVAL (direct) + CMP + JMP_FALSE/TRUE */
        if (op == CH_OP_GET_UPVAL && p + 2u <= L->backPc && !isTarget[p + 1u] && !isTarget[p + 2u]) {
            uint32_t w2 = canon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            uint32_t w3 = canon[p + 2u];
            uint32_t jmpOp = w3 & 0xFFu;
            if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                ((c2 == a && b2 != a) || (b2 == a && c2 != a)) &&
                (jmpOp == CH_OP_JMP_FALSE || jmpOp == CH_OP_JMP_TRUE) &&
                ((w3 >> 8) & 0xFFu) == a2 &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 2u, a2) &&
                (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                uint32_t tgtPc = (uint32_t)((int32_t)(p + 2u) + 1 + jSbx);
                uint32_t bailIdx = GET_IBAIL(p);
                int hw = jit_find_hoist_upval(L, rb, 0u);
                uint32_t xUpv = 0u;
                if (hw >= 0) {
                    if ((hw & JIT_INT_FP_TAG) != 0) { e_fmov_x_d(b, 0, (uint32_t)hw & 31u); xUpv = 0u; }
                    else xUpv = (uint32_t)hw;
                } else {
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                    xUpv = 0u;
                }
                uint32_t other = (c2 == a) ? b2 : c2;
                uint32_t xOther = jit_int_load(jc, b, L, other, 1, bailIdx);
                if (c2 == a) e_cmp64(b, xOther, xUpv);
                else e_cmp64(b, xUpv, xOther);
                uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op2) : jit_icmp_true_cond(op2);
                if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_IEXIT(cond, tgtPc);
                else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                p += 3u;
                continue;
            }
        }

        /* Fused LOAD_INT/LOAD_CONST + CMP + JMP or LOAD_INT/LOAD_CONST + ALU */
        if ((op == CH_OP_LOAD_INT || op == CH_OP_LOAD_CONST) && p + 1u <= L->backPc && !isTarget[p + 1u]) {
            uint32_t w2 = canon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            if (c2 == a && b2 != a) {
                int64_t immVal = (op == CH_OP_LOAD_INT) ? (int64_t)sbx : (int64_t)fm->consts[bx];
                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                    p + 2u <= L->backPc && !isTarget[p + 2u] &&
                    ((canon[p + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[p + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                    ((canon[p + 2u] >> 8) & 0xFFu) == a2 &&
                    jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 2u, a2) &&
                    (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                    uint32_t w3 = canon[p + 2u];
                    uint32_t jmpOp = w3 & 0xFFu;
                    int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                    uint32_t tgtPc = (uint32_t)((int32_t)(p + 2u) + 1 + jSbx);
                    uint32_t bailIdx = GET_IBAIL(p);
                    uint32_t xL = jit_int_load(jc, b, L, b2, 0, bailIdx);
                    if (immVal == 0) {
                        e_cmp64(b, xL, R_ZR);
                    } else {
                        e_imm64(b, 9, (uint64_t)immVal);
                        e_cmp64(b, xL, 9);
                    }
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op2) : jit_icmp_true_cond(op2);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                        EMIT_IEXIT(cond, tgtPc);
                    } else if (specBrCount < 256u) {
                        specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                    }
                    p += 3u;
                    continue;
                }
                if ((op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                    (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                    uint32_t bailIdx = GET_IBAIL(p);
                    uint32_t xL = jit_int_load(jc, b, L, b2, 1, bailIdx);
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB) {
                        if (immVal >= 0 && immVal <= 4095) {
                            if (op2 == CH_OP_ADD) e_add64_imm(b, 0, xL, (uint32_t)immVal);
                            else e_sub64_imm(b, 0, xL, (uint32_t)immVal);
                        } else {
                            e_imm64(b, 9, (uint64_t)immVal);
                            if (op2 == CH_OP_ADD) e_add64_reg(b, 0, xL, 9);
                            else e_sub64_reg(b, 0, xL, 9);
                        }
                        int64_t nLo, nHi;
                        int safe = (op2 == CH_OP_ADD)
                            ? jit_int_range_add_safe(rMin[b2], rMax[b2], immVal, immVal, &nLo, &nHi)
                            : jit_int_range_sub_safe(rMin[b2], rMax[b2], immVal, immVal, &nLo, &nHi);
                        if (!safe) jit_int_check_52(jc, b, 0, bailIdx);
                        jit_int_store(b, L, a2, 0);
                        ON_REG_WRITE(a2);
                        rMin[a2] = nLo; rMax[a2] = nHi;
                    } else if (op2 == CH_OP_MUL) {
                        int64_t nLo, nHi; int noNZ = 0;
                        int safe = jit_int_range_mul_safe(rMin[b2], rMax[b2], immVal, immVal, &nLo, &nHi, &noNZ);
                        e_imm64(b, 10, (uint64_t)immVal);
                        if (safe) {
                            e_mul64(b, 0, xL, 10);
                        } else {
                            e_smulh(b, 9, xL, 10);
                            e_mul64(b, 0, xL, 10);
                            e_asr64(b, 10, 0, 63);
                            e_cmp64(b, 9, 10);
                            uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                            jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                            jit_int_check_52(jc, b, 0, bailIdx);
                        }
                        if (!noNZ && immVal <= 0) {
                            uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                            if (immVal < 0) {
                                uint32_t brNegZ = e_b_raw(b, 0);
                                jc_add_fixup(jc, 0, brNegZ, FIX_B26, TGT_COLD, bailIdx);
                            } else {
                                e_cmp64(b, xL, R_ZR);
                                uint32_t brNegZ = e_bcond_raw(b, A64_LT, 0);
                                jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailIdx);
                            }
                            patch_b19_local(b, brNz, b->len);
                        }
                        jit_int_store(b, L, a2, 0);
                        ON_REG_WRITE(a2);
                        rMin[a2] = nLo; rMax[a2] = nHi;
                    } else {
                        uint32_t uimm = (uint32_t)(int32_t)immVal;
                        if (op2 == CH_OP_SHL) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_lsl32(b, 0, xL, sh); else e_mov32(b, 0, xL);
                            e_sxtw(b, 0, 0);
                        } else if (op2 == CH_OP_SHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_asr32(b, 0, xL, sh); else e_mov32(b, 0, xL);
                            e_sxtw(b, 0, 0);
                        } else if (op2 == CH_OP_USHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_lsr32(b, 0, xL, sh); else e_mov32(b, 0, xL);
                        } else if (op2 == CH_OP_BIT_AND && jit_mask_bits(uimm) > 0u) {
                            /* Single ARM64 logical immediate AND (auto zero/sign-extends to 64-bit!) */
                            e_and32_mask_bits(b, 0, xL, jit_mask_bits(uimm));
                        } else {
                            e_imm32(b, 9, uimm);
                            if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 0, xL, 9);
                            else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 0, xL, 9);
                            else e_eor32_reg(b, 0, xL, 9);
                            e_sxtw(b, 0, 0);
                        }
                        jit_int_store(b, L, a2, 0);
                        ON_REG_WRITE(a2);
                        jit_int_range_bit_imm(op2, rMin[b2], rMax[b2], uimm, &rMin[a2], &rMax[a2]);
                    }
                    p += 2u;
                    continue;
                }
            }
        }

        /* Fused CMP + JMP_FALSE / JMP_TRUE */
        if (op >= CH_OP_LT && op <= CH_OP_STRICT_NEQ &&
            p + 1u <= L->backPc && !isTarget[p + 1u] &&
            ((canon[p + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[p + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
            ((canon[p + 1u] >> 8) & 0xFFu) == a &&
            jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 1u, a)) {
            uint32_t w2 = canon[p + 1u];
            uint32_t jmpOp = w2 & 0xFFu;
            int32_t jSbx = (int32_t)(int16_t)(w2 >> 16);
            uint32_t tgtPc = (uint32_t)((int32_t)(p + 1u) + 1 + jSbx);
            uint32_t bailIdx = GET_IBAIL(p);
            uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
            uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
            e_cmp64(b, xL, xR);
            uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op) : jit_icmp_true_cond(op);
            if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                EMIT_IEXIT(cond, tgtPc);
            } else if (specBrCount < 256u) {
                specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
            }
            p += 2u;
            continue;
        }

        uint32_t bailIdx = GET_IBAIL(p);
        switch (op) {
            case CH_OP_NOP: break;
            case CH_OP_LOAD_INT:
                e_imm64(b, 0, (uint64_t)(int64_t)sbx);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = rMax[a] = (int64_t)sbx;
                break;
            case CH_OP_LOAD_CONST: {
                int64_t iv = (int64_t)fm->consts[bx];
                e_imm64(b, 0, (uint64_t)iv);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = rMax[a] = iv;
                break;
            }
            case CH_OP_MOVE:
                if (a != rb) {
                    uint32_t xS = jit_int_load(jc, b, L, rb, 0, bailIdx);
                    jit_int_store(b, L, a, xS);
                    ON_REG_WRITE(a);
                    if ((int32_t)rb == lastElemIdx && lastElemArr >= 0) lastElemAlias = (int32_t)a;
                    if ((int32_t)rb == validIdx && validArr >= 0) validAlias = (int32_t)a;
                    rMin[a] = rMin[rb]; rMax[a] = rMax[rb];
                }
                break;
            case CH_OP_ADD: case CH_OP_SUB: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                if (op == CH_OP_ADD) e_add64_reg(b, 0, xL, xR);
                else e_sub64_reg(b, 0, xL, xR);
                int64_t nLo, nHi;
                int safe = (op == CH_OP_ADD)
                    ? jit_int_range_add_safe(rMin[rb], rMax[rb], rMin[rc], rMax[rc], &nLo, &nHi)
                    : jit_int_range_sub_safe(rMin[rb], rMax[rb], rMin[rc], rMax[rc], &nLo, &nHi);
                if (!safe) jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = nLo; rMax[a] = nHi;
                break;
            }
            case CH_OP_MUL: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                int64_t nLo, nHi; int noNZ = 0;
                int safe = jit_int_range_mul_safe(rMin[rb], rMax[rb], rMin[rc], rMax[rc], &nLo, &nHi, &noNZ);
                if (safe) {
                    e_mul64(b, 0, xL, xR);
                } else {
                    e_smulh(b, 9, xL, xR);
                    e_mul64(b, 0, xL, xR);
                    e_asr64(b, 10, 0, 63);
                    e_cmp64(b, 9, 10);
                    uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                    jit_int_check_52(jc, b, 0, bailIdx);
                }
                if (!noNZ) {
                    /* Exact IEEE-754 -0.0 guard: if result == 0 and (xL | xR) < 0 -> bail */
                    uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                    e_orr64_reg(b, 9, xL, xR);
                    e_cmp64(b, 9, R_ZR);
                    uint32_t brNegZ = e_bcond_raw(b, A64_LT, 0);
                    jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailIdx);
                    patch_b19_local(b, brNz, b->len);
                }
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = nLo; rMax[a] = nHi;
                break;
            }
            case CH_OP_NEG: {
                uint32_t xS = jit_int_load(jc, b, L, rb, 1, bailIdx);
                uint32_t brZero = e_cbz64_raw(b, xS, 0);
                jc_add_fixup(jc, 0, brZero, FIX_BC19, TGT_COLD, bailIdx); /* -0 -> -0.0 */
                e_sub64_reg(b, 0, R_ZR, xS);
                jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = -JIT_INT52_LIM; rMax[a] = JIT_INT52_LIM - 1;
                break;
            }
            case CH_OP_INC_REG:
            case CH_OP_DEC_REG: {
                uint32_t xS = jit_int_load(jc, b, L, a, 1, bailIdx);
                if (op == CH_OP_INC_REG) e_add64_imm(b, 0, xS, 1);
                else e_sub64_imm(b, 0, xS, 1);
                int64_t nLo, nHi;
                int safe = (op == CH_OP_INC_REG)
                    ? jit_int_range_add_safe(rMin[a], rMax[a], 1, 1, &nLo, &nHi)
                    : jit_int_range_sub_safe(rMin[a], rMax[a], 1, 1, &nLo, &nHi);
                if (!safe) jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = nLo; rMax[a] = nHi;
                break;
            }
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                if (op == CH_OP_BIT_AND)      { e_and32_reg(b, 0, xL, xR); e_sxtw(b, 0, 0); }
                else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, 0, xL, xR); e_sxtw(b, 0, 0); }
                else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, 0, xL, xR); e_sxtw(b, 0, 0); }
                else if (op == CH_OP_SHL)     { e_lslv32(b, 0, xL, xR);    e_sxtw(b, 0, 0); }
                else if (op == CH_OP_SHR)     { e_asrv32(b, 0, xL, xR);    e_sxtw(b, 0, 0); }
                else                          { e_lsrv32(b, 0, xL, xR); }
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                if (rMin[rc] == rMax[rc] && rMin[rc] >= 0 && rMin[rc] <= 0x7FFFFFFFLL) {
                    jit_int_range_bit_imm(op, rMin[rb], rMax[rb], (uint32_t)rMin[rc], &rMin[a], &rMax[a]);
                } else {
                    rMin[a] = (op == CH_OP_USHR) ? 0 : -2147483648LL;
                    rMax[a] = (op == CH_OP_USHR) ? 4294967295LL : 2147483647LL;
                }
                break;
            }
            case CH_OP_BIT_NOT: {
                uint32_t xS = jit_int_load(jc, b, L, rb, 0, bailIdx);
                e_mvn32(b, 0, xS);
                e_sxtw(b, 0, 0);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = -2147483648LL; rMax[a] = 2147483647LL;
                break;
            }
            case CH_OP_GET_LENGTH: {
                int8_t ai = L->regToArr[rb];
                if (ai >= 0) {
                    uint32_t rLen = (ai == 0) ? 14u : 15u;
                    e_mov32(b, 0, rLen);
                    jit_int_store(b, L, a, 0);
                    ON_REG_WRITE(a);
                    rMin[a] = 0; rMax[a] = 2147483647LL;
                } else {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                }
                break;
            }
            case CH_OP_GET_ELEM: {
                int8_t ai = L->regToArr[rb];
                if (ai < 0) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                    break;
                }
                /* Sound intra-BB redundant load hit (e.g. a[i] followed by a[i++] before any SET_ELEM)! */
                if ((int32_t)rb == lastElemArr &&
                    ((int32_t)rc == lastElemIdx || (int32_t)rc == lastElemAlias) &&
                    lastElemVal >= 0 && L->regToD[lastElemVal] >= 0) {
                    uint32_t xCached = jit_int_load(jc, b, L, (uint32_t)lastElemVal, 0, bailIdx);
                    jit_int_store(b, L, a, xCached);
                    ON_REG_WRITE(a);
                    rMin[a] = rMin[lastElemVal]; rMax[a] = rMax[lastElemVal];
                    break;
                }
                uint32_t rPtr = (ai == 0) ? R_ARR0 : R_ARR1;
                uint32_t rLen = (ai == 0) ? 14u : 15u;
                uint32_t rKind = (ai == 0) ? 16u : 17u;
                uint32_t xKey = jit_int_load(jc, b, L, rc, 1, bailIdx);
                /* Single unsigned compare handles both < 0 and >= len! */
                e_cmp64(b, xKey, rLen);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);

                /* Compact hot kinds inline (PACKED_SV SMI + UINT8); INT32 / PACKED_DOUBLE live in coldB */
                JitBuf *cb = &jc->coldB;
                uint32_t coldOtherIdx = cb->len;
                e_cmp32_imm(cb, rKind, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(cb, A64_NE, 0);
                e_ldrsw_idx(cb, 0, rPtr, xKey);
                uint32_t brColdDone1 = e_b_raw(cb, 0);
                patch_b19_local(cb, brNotI32, cb->len);
                e_ldr64_idx(cb, 0, rPtr, xKey);
                jit_int_unbox_reg_stream(jc, cb, 1u, 0u, 0u, bailIdx);
                patch_b26_local(cb, brColdDone1, cb->len);
                uint32_t brColdGeBack = e_b_raw(cb, 0);

                e_cmp32_imm(b, rKind, JIT_AKIND_PACKED_SV);
                uint32_t brNotSv = e_bcond_raw(b, A64_NE, 0);
                e_ldr32_idx(b, 9, rPtr, xKey);
                jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                uint32_t brDone0 = e_b_raw(b, 0);

                patch_b19_local(b, brNotSv, b->len);
                e_cmp32_imm(b, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotU8, FIX_BC19, TGT_COLD, coldOtherIdx);
                e_ldr8_idx(b, 0, rPtr, xKey);

                uint32_t doneGe = b->len;
                patch_b26_local(b, brDone0, doneGe);
                jc_add_fixup(jc, 1, brColdGeBack, FIX_B26, TGT_MAIN, doneGe);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = -JIT_INT52_LIM; rMax[a] = JIT_INT52_LIM - 1;
                if (L->regToD[a] >= 0 && a != rc) {
                    lastElemArr = (int32_t)rb;
                    lastElemIdx = (int32_t)rc;
                    lastElemAlias = -1;
                    lastElemVal = (int32_t)a;
                }
                if (a != rc) {
                    validArr = (int32_t)rb;
                    validIdx = (int32_t)rc;
                    validAlias = -1;
                }
                break;
            }
            case CH_OP_SET_ELEM: {
                int8_t ai = L->regToArr[a];
                if (ai < 0) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                    break;
                }
                uint32_t rPtr = (ai == 0) ? R_ARR0 : R_ARR1;
                uint32_t rLen = (ai == 0) ? 14u : 15u;
                uint32_t rKind = (ai == 0) ? 16u : 17u;
                uint32_t xKey = jit_int_load(jc, b, L, rb, 1, bailIdx);
                uint32_t xVal = jit_int_load(jc, b, L, rc, 0, bailIdx);
                int knownNonHole = ((int32_t)a == validArr &&
                                    ((int32_t)rb == validIdx || (int32_t)rb == validAlias));
                if (!knownNonHole) {
                    e_cmp64(b, xKey, rLen);
                    uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);
                }

                /* Ultra-tight PACKED_SV inline path; PACKED_DOUBLE / UINT8 / INT32 live in coldB */
                JitBuf *cb = &jc->coldB;
                uint32_t coldSeIdx = cb->len;
                uint32_t brNotPd = e_cbnz32_raw(cb, rKind, 0);
                e_scvtf_d_x(cb, 0, xVal);
                e_strd_idx(cb, 0, rPtr, xKey);
                uint32_t brSeCold1 = e_b_raw(cb, 0);
                patch_b19_local(cb, brNotPd, cb->len);
                e_cmp32_imm(cb, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(cb, A64_NE, 0);
                e_str8_idx(cb, xVal, rPtr, xKey);
                uint32_t brSeCold2 = e_b_raw(cb, 0);
                patch_b19_local(cb, brNotU8, cb->len);
                e_str32_idx(cb, xVal, rPtr, xKey);
                patch_b26_local(cb, brSeCold1, cb->len);
                patch_b26_local(cb, brSeCold2, cb->len);
                uint32_t brSeColdBack = e_b_raw(cb, 0);

                e_cmp32_imm(b, rKind, JIT_AKIND_PACKED_SV);
                uint32_t brNotSv = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotSv, FIX_BC19, TGT_COLD, coldSeIdx);
                if (!knownNonHole) {
                    e_ldr32_idx(b, 9, rPtr, xKey);
                    e_cmp32_imm(b, 9, CH_SV_EMPTY);
                    uint32_t brHole = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(jc, 0, brHole, FIX_BC19, TGT_COLD, bailIdx);
                }
                if (!(rMin[rc] >= -((int64_t)1 << 28) && rMax[rc] <= ((int64_t)1 << 28) - 1)) {
                    e_lsl64_35(b, 9, xVal);
                    e_asr64(b, 9, 9, 35);
                    e_cmp64(b, 9, xVal);
                    uint32_t brRng = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brRng, FIX_BC19, TGT_COLD, bailIdx);
                }
                e_lsl32(b, 9, xVal, 3);
                e_orr32_3(b, 9, 9);
                e_str32_idx(b, 9, rPtr, xKey);

                jc_add_fixup(jc, 1, brSeColdBack, FIX_B26, TGT_MAIN, b->len);
                lastElemArr = -1; lastElemIdx = -1; lastElemAlias = -1; lastElemVal = -1;
                validArr = -1; validIdx = -1; validAlias = -1;
                break;
            }
            case CH_OP_GET_UPVAL: {
                int hw = jit_find_hoist_upval(L, rb, 0u);
                if (hw >= 0) {
                    if ((hw & JIT_INT_FP_TAG) != 0) {
                        e_fmov_x_d(b, 0, (uint32_t)hw & 31u);
                        jit_int_store(b, L, a, 0);
                    } else {
                        jit_int_store(b, L, a, (uint32_t)hw);
                    }
                } else {
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                    jit_int_store(b, L, a, 0);
                }
                ON_REG_WRITE(a);
                rMin[a] = -JIT_INT52_LIM; rMax[a] = JIT_INT52_LIM - 1;
                break;
            }
            case CH_OP_LOAD_CELL:
                e_load_reg(b, 9, rb);
                e_lsr64(b, 10, 9, 48);
                e_cmp32_val(b, 10, 0xFFFFu, 0);
                {
                    uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                }
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                e_cmp32_imm(b, 9, CH_SV_EMPTY);
                {
                    uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                }
                jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                jit_int_store(b, L, a, 0);
                ON_REG_WRITE(a);
                rMin[a] = -JIT_INT52_LIM; rMax[a] = JIT_INT52_LIM - 1;
                break;
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                e_cmp64(b, xL, xR);
                e_imm64(b, 9, CH_ETAG_TRUE);
                e_imm64(b, 10, CH_ETAG_FALSE);
                e_csel64(b, 0, 9, 10, jit_icmp_true_cond(op));
                e_store_reg(b, 0, a);
                ON_REG_WRITE(a);
                break;
            }
            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: {
                uint32_t tgtPc = (uint32_t)((int32_t)p + 1 + sbx);
                e_load_reg(b, 0, a);
                e_imm64(b, 9, CH_ETAG_TRUE);
                e_imm64(b, 10, CH_ETAG_FALSE);
                e_cmp64(b, 0, 9);
                uint32_t brIsT = e_bcond_raw(b, A64_EQ, 0);
                e_cmp64(b, 0, 10);
                uint32_t brNotB = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotB, FIX_BC19, TGT_COLD, bailIdx);
                if (op == CH_OP_JMP_FALSE) {
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_IEXIT(0xFFu, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                    patch_b19_local(b, brIsT, b->len);
                } else {
                    uint32_t brFall = e_b_raw(b, 0);
                    patch_b19_local(b, brIsT, b->len);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_IEXIT(0xFFu, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                    patch_b26_local(b, brFall, b->len);
                }
                break;
            }
            case CH_OP_JMP: {
                uint32_t tgtPc = (uint32_t)((int32_t)p + 1 + sbx);
                if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                    EMIT_IEXIT(0xFFu, tgtPc);
                } else if (specBrCount < 256u) {
                    specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                }
                break;
            }
            default: {
                uint32_t brBail = e_b_raw(b, 0);
                jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                break;
            }
        }
        p += jit_insn_words(w);
    }

    jit_int_spill_all(b, L);
    uint32_t brSpecFallOut = e_b_raw(b, 0);
    jc_add_fixup(jc, 0, brSpecFallOut, FIX_B26, TGT_PC, L->backPc + 1u);

    for (uint32_t i = 0; i < specBrCount; i++) {
        uint32_t dstOff = specPcOff[specBrs[i].dstPc - L->hdrPc];
        if (dstOff == 0xFFFFFFFFu) { jc->fail = 1; break; }
        if (specBrs[i].kind == FIX_B26) patch_b26_local(b, specBrs[i].srcIdx, dstOff);
        else patch_b19_local(b, specBrs[i].srcIdx, dstOff);
    }

    uint32_t genericHdrOff = b->len;
    for (uint32_t i = 0; i < preFailCount; i++) {
        patch_b19_local(b, preFailBr[i], genericHdrOff);
    }

    free(specPcOff);
    free(bailStubCold);
    #undef GET_IBAIL
    #undef EMIT_IEXIT
    #undef RESET_BB_STATE
    #undef ON_REG_WRITE
}

/* -------------------------------------------------------------------------
 * Tier B: Dual-Domain Guarded Inner Loop Emitter
 *   - Up to 21 caller-saved FP double regs (d3..d7, d16..d31)
 *   - Up to 9 caller-saved GP int64 regs (x2..x8, x12..x13 minus arr2/arr3 regs)
 *     for integer indices, counters, and invariant integer upvals
 *   - Up to 4 GP-held arrays (all 4 kinds packed into w16: kind0..3 in 4-bit nibbles!)
 *   - Sound Preheader Linear Induction Variable BCE for single-block counted loops
 *   - ZERO C calls, ZERO callee-saved FP spills!
 *   Scratches ONLY: x0, x1, x9, x10, x11, d0, d1, d2 (plus x17 for huge frame offsets)!
 * ------------------------------------------------------------------------- */

static void jit_loop_spill_all(JitBuf *b, const JitLoopInfo *L) {
    for (uint32_t i = 0; i < L->numPromo; i++) {
        if (L->promoDirty[i]) {
            int8_t hw = L->regToD[L->promoRegs[i]];
            if (jit_tb_is_int_hw(hw)) {
                e_scvtf_d_x(b, 0, jit_tb_gp(hw));
                e_strd(b, 0, R_REGS, (uint32_t)L->promoRegs[i] * 8u);
            } else {
                e_strd(b, (uint32_t)hw, R_REGS, (uint32_t)L->promoRegs[i] * 8u);
            }
        }
    }
}

static uint32_t jit_loop_load_d(JitCtx *jc, JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t tmpD, uint32_t bailColdIdx) {
    int8_t hw = L->regToD[r];
    if (hw >= 0) {
        if (jit_tb_is_int_hw(hw)) {
            e_scvtf_d_x(b, tmpD, jit_tb_gp(hw));
            return tmpD;
        }
        return (uint32_t)hw;
    }
    e_load_reg(b, 0, r);
    e_cmp64(b, 0, R_TAGBASE);
    uint32_t br = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, br, FIX_BC19, TGT_COLD, bailColdIdx);
    e_fmov_d_x(b, tmpD, 0);
    return tmpD;
}

static void jit_loop_store_d(JitCtx *jc, JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t srcD, uint32_t bailColdIdx) {
    int8_t hw = L->regToD[r];
    if (hw >= 0) {
        if (jit_tb_is_int_hw(hw)) {
            uint32_t gp = jit_tb_gp(hw);
            e_fjcvtzs(b, 9, srcD);
            uint32_t brNi = e_bcond_raw(b, A64_NE, 0);
            jc_add_fixup(jc, 0, brNi, FIX_BC19, TGT_COLD, bailColdIdx);
            e_sxtw(b, gp, 9);
        } else {
            uint32_t dstD = (uint32_t)hw;
            if (dstD != srcD) e_fmov_d_d(b, dstD, srcD);
        }
    } else {
        e_strd(b, srcD, R_REGS, r * 8u);
    }
}

static inline uint32_t jit_tb_dst_d(const JitLoopInfo *L, uint32_t r) {
    int8_t hw = L->regToD[r];
    return (hw >= 0 && !jit_tb_is_int_hw(hw)) ? (uint32_t)hw : 0u;
}

/* Unpack a SmallValue in w9 (SMI or BOXED_DOUBLE) into dstD; bail on anything else. Clobbers w10. */
static void jit_dbl_unpack_sv_w9_stream(JitCtx *jc, JitBuf *b, uint32_t stream, uint32_t dstD, uint32_t bailColdIdx) {
    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 9, 9, 3);
    e_scvtf_d_w(b, dstD, 9);
    uint32_t brDone = e_b_raw(b, 0);
    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 10, CH_STAG_BOXED_DOUBLE);
    uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, stream, brNotBox, FIX_BC19, TGT_COLD, bailColdIdx);
    e_and32_not7(b, 9, 9);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldrd(b, dstD, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    patch_b26_local(b, brDone, b->len);
}

static void jit_dbl_unpack_preheader_w9(JitBuf *b, uint32_t dstD, uint32_t *failBr, uint32_t *failCount) {
    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 9, 9, 3);
    e_scvtf_d_w(b, dstD, 9);
    uint32_t brDone = e_b_raw(b, 0);
    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 10, CH_STAG_BOXED_DOUBLE);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_NE, 0);
    e_and32_not7(b, 9, 9);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldrd(b, dstD, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    patch_b26_local(b, brDone, b->len);
}

static void jit_tb_add_imm64(JitBuf *b, uint32_t dstX, uint32_t srcX, int64_t off) {
    if (off == 0) {
        if (dstX != srcX) e_mov64(b, dstX, srcX);
    } else if (off > 0 && off <= 4095) {
        e_add64_imm(b, dstX, srcX, (uint32_t)off);
    } else if (off < 0 && -off <= 4095) {
        e_sub64_imm(b, dstX, srcX, (uint32_t)(-off));
    } else {
        e_imm64(b, 10, (uint64_t)off);
        e_add64_reg(b, dstX, srcX, 10);
    }
}

static void jit_emit_promoted_loop(
    JitCtx *jc, JitBuf *b,
    const JitLoopInfo *L, const ChFuncMeta *fm,
    const uint32_t *canon, const uint8_t *isTarget,
    uint32_t *outGenericFixups, uint32_t *outGenericFixCount
) {
    const uint32_t span = L->backPc - L->hdrPc + 1u;
    uint32_t *specPcOff = (uint32_t *)malloc((size_t)span * 4u);
    uint32_t *bailStubCold = (uint32_t *)malloc((size_t)span * 4u);
    uint8_t *bceSkip = (uint8_t *)calloc((size_t)span, 1u);
    if (!specPcOff || !bailStubCold || !bceSkip) {
        free(specPcOff); free(bailStubCold); free(bceSkip);
        return;
    }
    for (uint32_t i = 0; i < span; i++) { specPcOff[i] = 0xFFFFFFFFu; bailStubCold[i] = 0xFFFFFFFFu; }

    typedef struct { uint32_t srcIdx; uint32_t dstPc; uint8_t kind; } SpecBr;
    SpecBr specBrs[256];
    uint32_t specBrCount = 0;

    uint32_t preFailBr[384];
    uint32_t preFailCount = 0;

    /* --- Preheader Linear Induction Variable BCE Analysis ---
     * For single-block counted loops (header: i < lim or i <= lim exiting > backPc; body: zero
     * internal branches; backedge: JMP hdrPc; ivDelta[i] == +1), prove exact endpoint bounds
     * once in the preheader so per-access bounds checks and IV overflow checks are elided! */
    typedef struct {
        uint8_t ai;
        uint8_t baseGp;
        int8_t  stride;
        int32_t minOff;
        int32_t maxOff;
    } BceCheck;
    BceCheck bceChecks[16];
    uint32_t bceCheckCount = 0;
    uint8_t ivSafe52[256];
    memset(ivSafe52, 0, sizeof(ivSafe52));
    int bceActive = 0;
    uint32_t bceIvReg = 0;
    uint32_t bceIvGp = 0;
    uint32_t bceCmpOp = 0; /* CH_OP_LT or CH_OP_LE */
    int bceLimKind = 0; /* 1 = GP reg, 2 = int64 imm */
    uint32_t bceLimGp = 0;
    int64_t bceLimImm = 0;

    {
        uint32_t hp = L->hdrPc;
        uint32_t hw0 = canon[hp];
        uint32_t hop0 = hw0 & 0xFFu;
        uint32_t afterHdr = 0;
        uint32_t cmpOp = 0, cmpL = 256u, cmpR = 256u;
        int limKind = 0;
        uint32_t limGp = 0;
        int64_t limImm = 0;
        int hdrMatched = 0;
        uint32_t exitTgt = 0;

        /* Pattern 1: GET_UPVAL + LOAD_CELL + CMP + JMP_FALSE */
        if (hop0 == CH_OP_GET_UPVAL && hp + 3u <= L->backPc &&
            !isTarget[hp + 1u] && !isTarget[hp + 2u] && !isTarget[hp + 3u] &&
            (canon[hp + 1u] & 0xFFu) == CH_OP_LOAD_CELL &&
            ((canon[hp + 1u] >> 16) & 0xFFu) == ((hw0 >> 8) & 0xFFu)) {
            uint32_t dst = (canon[hp + 1u] >> 8) & 0xFFu;
            uint32_t upvIdx = (hw0 >> 16) & 0xFFu;
            uint32_t w3 = canon[hp + 2u];
            uint32_t op3 = w3 & 0xFFu;
            uint32_t a3 = (w3 >> 8) & 0xFFu;
            uint32_t b3 = (w3 >> 16) & 0xFFu;
            uint32_t c3 = (w3 >> 24) & 0xFFu;
            uint32_t w4 = canon[hp + 3u];
            int uhw = jit_find_hoist_upval(L, upvIdx, 1u);
            if ((op3 == CH_OP_LT || op3 == CH_OP_LE) && c3 == dst && b3 != dst &&
                (w4 & 0xFFu) == CH_OP_JMP_FALSE && ((w4 >> 8) & 0xFFu) == a3 &&
                uhw >= 0 && jit_tb_is_int_hw((int8_t)uhw) &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, hp + 3u, a3) &&
                (a3 == dst || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, hp + 3u, dst))) {
                int32_t jSbx = (int32_t)(int16_t)(w4 >> 16);
                exitTgt = (uint32_t)((int32_t)(hp + 3u) + 1 + jSbx);
                cmpOp = op3; cmpL = b3; limKind = 1; limGp = jit_tb_gp((int8_t)uhw);
                afterHdr = hp + 4u; hdrMatched = 1;
            }
        }
        /* Pattern 2: GET_UPVAL + CMP + JMP_FALSE */
        if (!hdrMatched && hop0 == CH_OP_GET_UPVAL && hp + 2u <= L->backPc &&
            !isTarget[hp + 1u] && !isTarget[hp + 2u]) {
            uint32_t dst = (hw0 >> 8) & 0xFFu;
            uint32_t upvIdx = (hw0 >> 16) & 0xFFu;
            uint32_t w2 = canon[hp + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            uint32_t w3 = canon[hp + 2u];
            int uhw = jit_find_hoist_upval(L, upvIdx, 0u);
            if ((op2 == CH_OP_LT || op2 == CH_OP_LE) && c2 == dst && b2 != dst &&
                (w3 & 0xFFu) == CH_OP_JMP_FALSE && ((w3 >> 8) & 0xFFu) == a2 &&
                uhw >= 0 && jit_tb_is_int_hw((int8_t)uhw) &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, hp + 2u, a2) &&
                (a2 == dst || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, hp + 2u, dst))) {
                int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                exitTgt = (uint32_t)((int32_t)(hp + 2u) + 1 + jSbx);
                cmpOp = op2; cmpL = b2; limKind = 1; limGp = jit_tb_gp((int8_t)uhw);
                afterHdr = hp + 3u; hdrMatched = 1;
            }
        }
        /* Pattern 3: LOAD_INT/LOAD_CONST + CMP + JMP_FALSE */
        if (!hdrMatched && (hop0 == CH_OP_LOAD_INT || hop0 == CH_OP_LOAD_CONST) &&
            hp + 2u <= L->backPc && !isTarget[hp + 1u] && !isTarget[hp + 2u]) {
            uint32_t dst = (hw0 >> 8) & 0xFFu;
            uint32_t w2 = canon[hp + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            uint32_t w3 = canon[hp + 2u];
            int64_t iv = 0;
            int ivOk = (hop0 == CH_OP_LOAD_INT) ? (iv = (int64_t)(int16_t)(hw0 >> 16), 1)
                                                : jit_is_exact_int_const(fm, hw0 >> 16, &iv);
            if (ivOk && iv >= -2147483648LL && iv <= 2147483647LL &&
                (op2 == CH_OP_LT || op2 == CH_OP_LE) && c2 == dst && b2 != dst &&
                (w3 & 0xFFu) == CH_OP_JMP_FALSE && ((w3 >> 8) & 0xFFu) == a2 &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, hp + 2u, a2) &&
                (a2 == dst || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, hp + 2u, dst))) {
                int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                exitTgt = (uint32_t)((int32_t)(hp + 2u) + 1 + jSbx);
                cmpOp = op2; cmpL = b2; limKind = 2; limImm = iv;
                afterHdr = hp + 3u; hdrMatched = 1;
            }
        }
        /* Pattern 4: CMP + JMP_FALSE */
        if (!hdrMatched && (hop0 == CH_OP_LT || hop0 == CH_OP_LE) &&
            hp + 1u <= L->backPc && !isTarget[hp + 1u]) {
            uint32_t a1 = (hw0 >> 8) & 0xFFu;
            uint32_t b1 = (hw0 >> 16) & 0xFFu;
            uint32_t c1 = (hw0 >> 24) & 0xFFu;
            uint32_t w2 = canon[hp + 1u];
            if ((w2 & 0xFFu) == CH_OP_JMP_FALSE && ((w2 >> 8) & 0xFFu) == a1 &&
                jit_tb_is_int_hw(L->regToD[c1]) &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, hp + 1u, a1)) {
                int32_t jSbx = (int32_t)(int16_t)(w2 >> 16);
                exitTgt = (uint32_t)((int32_t)(hp + 1u) + 1 + jSbx);
                cmpOp = hop0; cmpL = b1; cmpR = c1; limKind = 1; limGp = jit_tb_gp(L->regToD[c1]);
                afterHdr = hp + 2u; hdrMatched = 1;
            }
        }

        if (hdrMatched && exitTgt > L->backPc && cmpL < 256u &&
            jit_tb_is_int_hw(L->regToD[cmpL]) && (canon[L->backPc] & 0xFFu) == CH_OP_JMP) {
            /* Verify single-block body (no internal branches between afterHdr and backPc - 1)
             * and classify basic IVs (only modified by INC_REG / DEC_REG) + invariant regs. */
            int singleBlock = 1;
            uint8_t bodyWritten[256];
            uint8_t ivDisqual[256];
            int32_t ivDelta[256];
            memset(bodyWritten, 0, sizeof(bodyWritten));
            memset(ivDisqual, 0, sizeof(ivDisqual));
            memset(ivDelta, 0, sizeof(ivDelta));

            uint32_t q = afterHdr;
            while (q < L->backPc) {
                if (isTarget[q]) { singleBlock = 0; break; }
                uint32_t qw = canon[q];
                uint32_t qop = qw & 0xFFu;
                uint32_t qa = (qw >> 8) & 0xFFu;
                if (qop == CH_OP_JMP || qop == CH_OP_JMP_FALSE || qop == CH_OP_JMP_TRUE) {
                    singleBlock = 0; break;
                }
                if (qop == CH_OP_INC_REG) {
                    bodyWritten[qa] = 1; ivDelta[qa] += 1;
                } else if (qop == CH_OP_DEC_REG) {
                    bodyWritten[qa] = 1; ivDelta[qa] -= 1;
                } else if (qop != CH_OP_SET_ELEM && qop != CH_OP_NOP) {
                    bodyWritten[qa] = 1; ivDisqual[qa] = 1;
                }
                q += jit_insn_words(qw);
            }
            /* Verify cmpL is live-in, has stride == +1, and if lim is a reg, it is invariant & live-in */
            int ivLive = 0, limOk = (limKind == 2 || cmpR >= 256u);
            for (uint32_t i = 0; i < L->numPromo; i++) {
                if (L->promoRegs[i] == cmpL && L->promoLiveIn[i]) ivLive = 1;
                if (cmpR < 256u && L->promoRegs[i] == cmpR && L->promoLiveIn[i] && !bodyWritten[cmpR]) limOk = 1;
            }
            if (singleBlock && ivLive && limOk && !ivDisqual[cmpL] && ivDelta[cmpL] == 1) {
                /* Symbolically walk the single-block body to collect affine array accesses! */
                uint8_t symKind[256]; /* 0 = unknown, 1 = baseGp + stride*t + off */
                uint8_t symBaseGp[256];
                uint8_t symBaseReg[256];
                int8_t  symStride[256];
                int32_t symOff[256];
                memset(symKind, 0, sizeof(symKind));

                for (uint32_t i = 0; i < L->numPromo; i++) {
                    uint32_t r = L->promoRegs[i];
                    if (L->promoLiveIn[i] && jit_tb_is_int_hw(L->regToD[r])) {
                        if (!bodyWritten[r]) {
                            symKind[r] = 1; symBaseGp[r] = (uint8_t)jit_tb_gp(L->regToD[r]);
                            symBaseReg[r] = (uint8_t)r; symStride[r] = 0; symOff[r] = 0;
                        } else if (!ivDisqual[r] && ivDelta[r] >= -4 && ivDelta[r] <= 4 && ivDelta[r] != 0) {
                            symKind[r] = 1; symBaseGp[r] = (uint8_t)jit_tb_gp(L->regToD[r]);
                            symBaseReg[r] = (uint8_t)r; symStride[r] = (int8_t)ivDelta[r]; symOff[r] = 0;
                        }
                    }
                }

                uint8_t ivUsedInBce[256];
                memset(ivUsedInBce, 0, sizeof(ivUsedInBce));
                int bceOk = 1;
                q = afterHdr;
                while (q < L->backPc) {
                    uint32_t qw = canon[q];
                    uint32_t qop = qw & 0xFFu;
                    uint32_t qa = (qw >> 8) & 0xFFu;
                    uint32_t qb = (qw >> 16) & 0xFFu;
                    uint32_t qc = (qw >> 24) & 0xFFu;
                    /* Fused LOAD_INT + ADD/SUB on affine key */
                    if (qop == CH_OP_LOAD_INT && q + 1u < L->backPc) {
                        uint32_t nw = canon[q + 1u];
                        uint32_t nop = nw & 0xFFu;
                        uint32_t na = (nw >> 8) & 0xFFu;
                        uint32_t nb = (nw >> 16) & 0xFFu;
                        uint32_t nc = (nw >> 24) & 0xFFu;
                        if ((nop == CH_OP_ADD || nop == CH_OP_SUB) && nc == qa && nb != qa &&
                            (na == qa || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, q + 2u, qa))) {
                            int32_t imm = (int32_t)(int16_t)(qw >> 16);
                            int64_t newOff = (int64_t)symOff[nb] + ((nop == CH_OP_ADD) ? (int64_t)imm : -(int64_t)imm);
                            if (symKind[nb] == 1u && newOff >= -1000000 && newOff <= 1000000) {
                                symKind[na] = 1u; symBaseGp[na] = symBaseGp[nb]; symBaseReg[na] = symBaseReg[nb];
                                symStride[na] = symStride[nb]; symOff[na] = (int32_t)newOff;
                            } else {
                                symKind[na] = 0u;
                            }
                            if (qa != na) symKind[qa] = 0u;
                            q += 2u;
                            continue;
                        }
                    }
                    if (qop == CH_OP_INC_REG) {
                        if (symKind[qa] == 1u) symOff[qa] += 1;
                    } else if (qop == CH_OP_DEC_REG) {
                        if (symKind[qa] == 1u) symOff[qa] -= 1;
                    } else if (qop == CH_OP_MOVE) {
                        symKind[qa] = symKind[qb]; symBaseGp[qa] = symBaseGp[qb];
                        symBaseReg[qa] = symBaseReg[qb]; symStride[qa] = symStride[qb]; symOff[qa] = symOff[qb];
                    } else if (qop == CH_OP_GET_ELEM || qop == CH_OP_SET_ELEM) {
                        uint32_t arrR = (qop == CH_OP_GET_ELEM) ? qb : qa;
                        uint32_t keyR = (qop == CH_OP_GET_ELEM) ? qc : qb;
                        int8_t ai = L->regToArr[arrR];
                        if (ai >= 0 && jit_tb_is_int_hw(L->regToD[keyR]) && symKind[keyR] == 1u) {
                            /* Merge into bceChecks by (ai, baseGp, stride) */
                            int found = -1;
                            for (uint32_t k = 0; k < bceCheckCount; k++) {
                                if (bceChecks[k].ai == (uint8_t)ai &&
                                    bceChecks[k].baseGp == symBaseGp[keyR] &&
                                    bceChecks[k].stride == symStride[keyR]) {
                                    found = (int)k; break;
                                }
                            }
                            if (found >= 0) {
                                if (symOff[keyR] < bceChecks[found].minOff) bceChecks[found].minOff = symOff[keyR];
                                if (symOff[keyR] > bceChecks[found].maxOff) bceChecks[found].maxOff = symOff[keyR];
                                bceSkip[q - L->hdrPc] = 1u;
                                ivUsedInBce[symBaseReg[keyR]] = 1u;
                            } else if (bceCheckCount < 16u) {
                                bceChecks[bceCheckCount++] = (BceCheck){
                                    (uint8_t)ai, symBaseGp[keyR], symStride[keyR], symOff[keyR], symOff[keyR]
                                };
                                bceSkip[q - L->hdrPc] = 1u;
                                ivUsedInBce[symBaseReg[keyR]] = 1u;
                            } else {
                                bceOk = 0;
                            }
                        }
                        if (qop == CH_OP_GET_ELEM) symKind[qa] = 0u;
                    } else if (qop != CH_OP_NOP) {
                        symKind[qa] = 0u;
                    }
                    q += jit_insn_words(qw);
                }

                if (bceOk && bceCheckCount > 0u) {
                    bceActive = 1;
                    bceIvReg = cmpL;
                    bceIvGp = jit_tb_gp(L->regToD[cmpL]);
                    bceCmpOp = cmpOp;
                    bceLimKind = limKind;
                    bceLimGp = limGp;
                    bceLimImm = limImm;
                    ivSafe52[cmpL] = 1u;
                    for (uint32_t r = 0; r < 256u; r++) {
                        if (ivUsedInBce[r] && !ivDisqual[r] && ivDelta[r] >= -4 && ivDelta[r] <= 4 && ivDelta[r] != 0) {
                            ivSafe52[r] = 1u;
                        }
                    }
                } else {
                    memset(bceSkip, 0, (size_t)span);
                    bceCheckCount = 0;
                }
            }
        }
    }

    /* Preheader: check !vm->hasFuelLimit ONCE */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    preFailBr[preFailCount++] = e_cbnz32_raw(b, 9, 0);

    /* Guard all up-to-4 arrays FIRST (packs all 4 kinds into w16, freeing w12/w13/w6 for GP ints!) */
    if (L->numArrs >= 1u) {
        jit_loop_guard_arr(b, L->arrRegs[0], L->arrWritten[0], R_ARR0, 14, 16,
                           L->usesGetLength ? 30u : 0xFFu, preFailBr, &preFailCount);
    }
    if (L->numArrs >= 2u) {
        jit_loop_guard_arr(b, L->arrRegs[1], L->arrWritten[1], R_ARR1, 15, 1,
                           L->usesGetLength ? 31u : 0xFFu, preFailBr, &preFailCount);
        e_lsl32(b, 1, 1, 4);
        e_orr32_reg(b, 16, 16, 1);
    }
    if (L->numArrs >= 3u) {
        jit_loop_guard_arr(b, L->arrRegs[2], L->arrWritten[2], 4, 5, 1, 0xFFu, preFailBr, &preFailCount);
        e_lsl32(b, 1, 1, 8);
        e_orr32_reg(b, 16, 16, 1);
    }
    if (L->numArrs >= 4u) {
        jit_loop_guard_arr(b, L->arrRegs[3], L->arrWritten[3], 7, 8, 1, 0xFFu, preFailBr, &preFailCount);
        e_lsl32(b, 1, 1, 12);
        e_orr32_reg(b, 16, 16, 1);
    }

    /* Load promoted GP int64 and FP double locals */
    for (uint32_t i = 0; i < L->numPromo; i++) {
        int8_t hw = L->regToD[L->promoRegs[i]];
        if (jit_tb_is_int_hw(hw)) {
            uint32_t gp = jit_tb_gp(hw);
            if (L->promoLiveIn[i]) {
                e_load_reg(b, 0, L->promoRegs[i]);
                jit_int_unbox_preheader(b, gp, preFailBr, &preFailCount);
            } else {
                e_mov64(b, gp, R_ZR);
            }
        } else {
            uint32_t dReg = (uint32_t)hw;
            if (L->promoLiveIn[i]) {
                e_load_reg(b, 0, L->promoRegs[i]);
                e_cmp64(b, 0, R_TAGBASE);
                preFailBr[preFailCount++] = e_bcond_raw(b, A64_HS, 0);
                e_fmov_d_x(b, dReg, 0);
            } else {
                e_fmov_d_x(b, dReg, R_ZR);
            }
        }
    }

    /* Hoist invariant upvals (GP int64 or FP double) */
    for (uint32_t u = 0; u < L->numUpvals; u++) {
        int8_t hw = (int8_t)L->upvals[u].hwReg;
        e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
        e_add64_uxtw(b, 9, R_CAGE, 9, 0);
        e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + (uint32_t)L->upvals[u].upvalIdx * 4u);
        if (L->upvals[u].isCell) {
            e_and32_7(b, 10, 9);
            e_cmp32_imm(b, 10, CH_STAG_CELL);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_NE, 0);
            e_and32_not7(b, 9, 9);
            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
            e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
            e_cmp32_imm(b, 9, CH_SV_EMPTY);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_EQ, 0);
        }
        if (jit_tb_is_int_hw(hw)) {
            jit_int_unpack_preheader_w9(b, jit_tb_gp(hw), preFailBr, &preFailCount);
        } else {
            jit_dbl_unpack_preheader_w9(b, (uint32_t)hw, preFailBr, &preFailCount);
        }
    }

    /* Emit Preheader Linear BCE checks (only when T > 0; T == 0 skips checks & exits at header!) */
    if (bceActive) {
        if (bceLimKind == 1) {
            e_sub64_reg(b, 9, bceLimGp, bceIvGp);
        } else {
            e_imm64(b, 10, (uint64_t)bceLimImm);
            e_sub64_reg(b, 9, 10, bceIvGp);
        }
        if (bceCmpOp == CH_OP_LT) e_sub64_imm(b, 9, 9, 1); /* x9 = tMax = T - 1 */
        e_cmp64(b, 9, R_ZR);
        uint32_t brZeroTrips = e_bcond_raw(b, A64_LT, 0);
        e_imm64(b, 10, UINT64_C(0x7FFFFFFF));
        e_cmp64(b, 9, 10);
        preFailBr[preFailCount++] = e_bcond_raw(b, A64_GE, 0);

        for (uint32_t k = 0; k < bceCheckCount; k++) {
            const BceCheck *bc = &bceChecks[k];
            uint32_t rLen = (bc->ai == 0) ? 14u : (bc->ai == 1) ? 15u : (bc->ai == 2) ? 5u : 8u;
            /* Compute x0 = lo, x1 = hi over t in [0, x9] */
            jit_tb_add_imm64(b, 0, bc->baseGp, (int64_t)bc->minOff);
            jit_tb_add_imm64(b, 1, bc->baseGp, (int64_t)bc->maxOff);
            if (bc->stride == 1) {
                e_add64_reg(b, 1, 1, 9);
            } else if (bc->stride == -1) {
                e_sub64_reg(b, 0, 0, 9);
            } else if (bc->stride > 1) {
                e_imm64(b, 10, (uint64_t)(int64_t)bc->stride);
                e_mul64(b, 10, 9, 10);
                e_add64_reg(b, 1, 1, 10);
            } else if (bc->stride < -1) {
                e_imm64(b, 10, (uint64_t)(int64_t)bc->stride);
                e_mul64(b, 10, 9, 10);
                e_add64_reg(b, 0, 0, 10);
            }
            e_cmp64(b, 0, R_ZR);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_LT, 0);
            e_cmp64(b, 1, rLen);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_GE, 0);
        }
        patch_b19_local(b, brZeroTrips, b->len);
    }
    if (preFailCount >= 380u) jc->fail = 1;

    #define GET_BAIL(pcVal) ({ \
        uint32_t _idx = (pcVal) - L->hdrPc; \
        if (bailStubCold[_idx] == 0xFFFFFFFFu) { \
            bailStubCold[_idx] = jc->coldB.len; \
            jit_loop_spill_all(&jc->coldB, L); \
            uint32_t _br = e_b_raw(&jc->coldB, 0); \
            if (*outGenericFixCount < 256u) { \
                outGenericFixups[(*outGenericFixCount) * 2u] = _br; \
                outGenericFixups[(*outGenericFixCount) * 2u + 1u] = (pcVal); \
                (*outGenericFixCount)++; \
            } else { jc->fail = 1; } \
        } \
        bailStubCold[_idx]; \
    })

    #define EMIT_EXIT_BRANCH(cond, exitPc) do { \
        uint32_t _c = jc->coldB.len; \
        jit_loop_spill_all(&jc->coldB, L); \
        uint32_t _b = e_b_raw(&jc->coldB, 0); \
        jc_add_fixup(jc, 1, _b, FIX_B26, TGT_PC, (exitPc)); \
        if ((cond) == 0xFFu) { \
            uint32_t _j = e_b_raw(b, 0); \
            jc_add_fixup(jc, 0, _j, FIX_B26, TGT_COLD, _c); \
        } else { \
            uint32_t _j = e_bcond_raw(b, (cond), 0); \
            jc_add_fixup(jc, 0, _j, FIX_BC19, TGT_COLD, _c); \
        } \
    } while (0)

    uint32_t p = L->hdrPc;
    while (p <= L->backPc) {
        specPcOff[p - L->hdrPc] = b->len;
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        uint32_t rc = (w >> 24) & 0xFFu;
        uint32_t bx = w >> 16;
        int32_t sbx = (int32_t)(int16_t)(w >> 16);

        /* Fused GET_UPVAL + LOAD_CELL (+ optional CMP + JMP_FALSE/TRUE) */
        if (op == CH_OP_GET_UPVAL && p + 1u <= L->backPc && !isTarget[p + 1u] &&
            (canon[p + 1u] & 0xFFu) == CH_OP_LOAD_CELL && ((canon[p + 1u] >> 16) & 0xFFu) == a) {
            uint32_t dst = (canon[p + 1u] >> 8) & 0xFFu;
            if (dst == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a)) {
                int hw = jit_find_hoist_upval(L, rb, 1u);
                if (p + 3u <= L->backPc && !isTarget[p + 2u] && !isTarget[p + 3u]) {
                    uint32_t w3 = canon[p + 2u];
                    uint32_t op3 = w3 & 0xFFu;
                    uint32_t a3 = (w3 >> 8) & 0xFFu;
                    uint32_t b3 = (w3 >> 16) & 0xFFu;
                    uint32_t c3 = (w3 >> 24) & 0xFFu;
                    uint32_t w4 = canon[p + 3u];
                    uint32_t jmpOp = w4 & 0xFFu;
                    if (op3 >= CH_OP_LT && op3 <= CH_OP_STRICT_NEQ &&
                        ((c3 == dst && b3 != dst) || (b3 == dst && c3 != dst)) &&
                        (jmpOp == CH_OP_JMP_FALSE || jmpOp == CH_OP_JMP_TRUE) &&
                        ((w4 >> 8) & 0xFFu) == a3 &&
                        jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 3u, a3) &&
                        (a3 == dst || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 3u, dst))) {
                        int32_t jSbx = (int32_t)(int16_t)(w4 >> 16);
                        uint32_t tgtPc = (uint32_t)((int32_t)(p + 3u) + 1 + jSbx);
                        uint32_t bailIdx = GET_BAIL(p);
                        uint32_t other = (c3 == dst) ? b3 : c3;
                        if (hw >= 0 && jit_tb_is_int_hw((int8_t)hw) && jit_tb_is_int_hw(L->regToD[other])) {
                            uint32_t xUpv = jit_tb_gp((int8_t)hw);
                            uint32_t xOth = jit_tb_gp(L->regToD[other]);
                            if (c3 == dst) e_cmp64(b, xOth, xUpv);
                            else e_cmp64(b, xUpv, xOth);
                            uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op3) : jit_icmp_true_cond(op3);
                            if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                            else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                        } else {
                            uint32_t dUpv = 1u;
                            if (hw >= 0) {
                                if (jit_tb_is_int_hw((int8_t)hw)) { e_scvtf_d_x(b, 1, jit_tb_gp((int8_t)hw)); dUpv = 1u; }
                                else dUpv = (uint32_t)hw;
                            } else {
                                e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                                e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                                e_and32_7(b, 10, 9);
                                e_cmp32_imm(b, 10, CH_STAG_CELL);
                                uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                                jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                                e_and32_not7(b, 9, 9);
                                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                                e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                                e_cmp32_imm(b, 9, CH_SV_EMPTY);
                                uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                                jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                                jit_dbl_unpack_sv_w9_stream(jc, b, 0u, 1u, bailIdx);
                                dUpv = 1u;
                            }
                            uint32_t dOth = jit_loop_load_d(jc, b, L, other, 0, bailIdx);
                            if (c3 == dst) e_fcmp(b, dOth, dUpv);
                            else e_fcmp(b, dUpv, dOth);
                            uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op3) : jit_fcmp_true_cond(op3);
                            if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                            else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                        }
                        p += 4u;
                        continue;
                    }
                }
                uint32_t bailIdx = GET_BAIL(p);
                if (hw >= 0) {
                    if (jit_tb_is_int_hw((int8_t)hw)) {
                        uint32_t xUpv = jit_tb_gp((int8_t)hw);
                        if (jit_tb_is_int_hw(L->regToD[dst])) {
                            uint32_t xDst = jit_tb_gp(L->regToD[dst]);
                            if (xDst != xUpv) e_mov64(b, xDst, xUpv);
                        } else {
                            uint32_t dstD = jit_tb_dst_d(L, dst);
                            e_scvtf_d_x(b, dstD, xUpv);
                            jit_loop_store_d(jc, b, L, dst, dstD, bailIdx);
                        }
                    } else {
                        jit_loop_store_d(jc, b, L, dst, (uint32_t)hw, bailIdx);
                    }
                } else {
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    e_and32_7(b, 10, 9);
                    e_cmp32_imm(b, 10, CH_STAG_CELL);
                    uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                    e_and32_not7(b, 9, 9);
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                    e_cmp32_imm(b, 9, CH_SV_EMPTY);
                    uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                    if (jit_tb_is_int_hw(L->regToD[dst])) {
                        jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                        e_mov64(b, jit_tb_gp(L->regToD[dst]), 0);
                    } else {
                        uint32_t dstD = jit_tb_dst_d(L, dst);
                        jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                        jit_loop_store_d(jc, b, L, dst, dstD, bailIdx);
                    }
                }
                p += 2u;
                continue;
            }
        }

        /* Fused GET_UPVAL (direct) + CMP + JMP_FALSE/TRUE */
        if (op == CH_OP_GET_UPVAL && p + 2u <= L->backPc && !isTarget[p + 1u] && !isTarget[p + 2u]) {
            uint32_t w2 = canon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            uint32_t w3 = canon[p + 2u];
            uint32_t jmpOp = w3 & 0xFFu;
            if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                ((c2 == a && b2 != a) || (b2 == a && c2 != a)) &&
                (jmpOp == CH_OP_JMP_FALSE || jmpOp == CH_OP_JMP_TRUE) &&
                ((w3 >> 8) & 0xFFu) == a2 &&
                jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 2u, a2) &&
                (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                uint32_t tgtPc = (uint32_t)((int32_t)(p + 2u) + 1 + jSbx);
                uint32_t bailIdx = GET_BAIL(p);
                int hw = jit_find_hoist_upval(L, rb, 0u);
                uint32_t other = (c2 == a) ? b2 : c2;
                if (hw >= 0 && jit_tb_is_int_hw((int8_t)hw) && jit_tb_is_int_hw(L->regToD[other])) {
                    uint32_t xUpv = jit_tb_gp((int8_t)hw);
                    uint32_t xOth = jit_tb_gp(L->regToD[other]);
                    if (c2 == a) e_cmp64(b, xOth, xUpv);
                    else e_cmp64(b, xUpv, xOth);
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op2) : jit_icmp_true_cond(op2);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                } else {
                    uint32_t dUpv = 1u;
                    if (hw >= 0) {
                        if (jit_tb_is_int_hw((int8_t)hw)) { e_scvtf_d_x(b, 1, jit_tb_gp((int8_t)hw)); dUpv = 1u; }
                        else dUpv = (uint32_t)hw;
                    } else {
                        e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                        e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                        e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                        jit_dbl_unpack_sv_w9_stream(jc, b, 0u, 1u, bailIdx);
                        dUpv = 1u;
                    }
                    uint32_t dOth = jit_loop_load_d(jc, b, L, other, 0, bailIdx);
                    if (c2 == a) e_fcmp(b, dOth, dUpv);
                    else e_fcmp(b, dUpv, dOth);
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op2) : jit_fcmp_true_cond(op2);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                }
                p += 3u;
                continue;
            }
        }

        /* Fused LOAD_INT/LOAD_CONST + CMP + JMP or LOAD_INT + ALU */
        if ((op == CH_OP_LOAD_INT || op == CH_OP_LOAD_CONST) && p + 1u <= L->backPc && !isTarget[p + 1u]) {
            uint32_t w2 = canon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            if (c2 == a && b2 != a) {
                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                    p + 2u <= L->backPc && !isTarget[p + 2u] &&
                    ((canon[p + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[p + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                    ((canon[p + 2u] >> 8) & 0xFFu) == a2 &&
                    jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 2u, a2) &&
                    (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                    uint32_t w3 = canon[p + 2u];
                    uint32_t jmpOp = w3 & 0xFFu;
                    int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                    uint32_t tgtPc = (uint32_t)((int32_t)(p + 2u) + 1 + jSbx);
                    uint32_t bailIdx = GET_BAIL(p);
                    int64_t iv = 0;
                    int isIntImm = (op == CH_OP_LOAD_INT) ? (iv = (int64_t)sbx, 1)
                                                          : jit_is_exact_int_const(fm, bx, &iv);
                    if (isIntImm && jit_tb_is_int_hw(L->regToD[b2])) {
                        uint32_t xL = jit_tb_gp(L->regToD[b2]);
                        if (iv == 0) e_cmp64(b, xL, R_ZR);
                        else { e_imm64(b, 9, (uint64_t)iv); e_cmp64(b, xL, 9); }
                        uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op2) : jit_icmp_true_cond(op2);
                        if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                        else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                    } else {
                        uint32_t dL = jit_loop_load_d(jc, b, L, b2, 0, bailIdx);
                        if (op == CH_OP_LOAD_INT && sbx == 0) {
                            e_fcmp0(b, dL);
                        } else if (op == CH_OP_LOAD_INT) {
                            double immD = (double)sbx;
                            uint64_t immBits = 0; memcpy(&immBits, &immD, 8);
                            e_imm64(b, 1, immBits);
                            e_fmov_d_x(b, 1, 1);
                            e_fcmp(b, dL, 1);
                        } else {
                            e_ldrd(b, 1, R_CONSTS, bx * 8u);
                            e_fcmp(b, dL, 1);
                        }
                        uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op2) : jit_fcmp_true_cond(op2);
                        if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                        else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                    }
                    p += 3u;
                    continue;
                }
                if (op == CH_OP_LOAD_INT &&
                    (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                    (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                    uint32_t bailIdx = GET_BAIL(p);
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL) {
                        if (jit_tb_is_int_hw(L->regToD[a2]) && jit_tb_is_int_hw(L->regToD[b2])) {
                            uint32_t xL = jit_tb_gp(L->regToD[b2]);
                            uint32_t xDst = jit_tb_gp(L->regToD[a2]);
                            int64_t immVal = (int64_t)sbx;
                            if (op2 == CH_OP_ADD || op2 == CH_OP_SUB) {
                                if (immVal >= 0 && immVal <= 4095) {
                                    if (op2 == CH_OP_ADD) e_add64_imm(b, 0, xL, (uint32_t)immVal);
                                    else e_sub64_imm(b, 0, xL, (uint32_t)immVal);
                                } else {
                                    e_imm64(b, 9, (uint64_t)immVal);
                                    if (op2 == CH_OP_ADD) e_add64_reg(b, 0, xL, 9);
                                    else e_sub64_reg(b, 0, xL, 9);
                                }
                                jit_int_check_52(jc, b, 0, bailIdx);
                            } else {
                                e_imm64(b, 10, (uint64_t)immVal);
                                e_smulh(b, 9, xL, 10);
                                e_mul64(b, 0, xL, 10);
                                e_asr64(b, 10, 0, 63);
                                e_cmp64(b, 9, 10);
                                uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                                jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                                jit_int_check_52(jc, b, 0, bailIdx);
                                if (immVal <= 0) {
                                    uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                                    if (immVal < 0) {
                                        uint32_t brNegZ = e_b_raw(b, 0);
                                        jc_add_fixup(jc, 0, brNegZ, FIX_B26, TGT_COLD, bailIdx);
                                    } else {
                                        e_cmp64(b, xL, R_ZR);
                                        uint32_t brNegZ = e_bcond_raw(b, A64_LT, 0);
                                        jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailIdx);
                                    }
                                    patch_b19_local(b, brNz, b->len);
                                }
                            }
                            e_mov64(b, xDst, 0);
                        } else {
                            uint32_t dL = jit_loop_load_d(jc, b, L, b2, 0, bailIdx);
                            uint32_t dstD = jit_tb_dst_d(L, a2);
                            if (sbx == 1) {
                                e_fmov_d_1(b, 1);
                            } else {
                                double immD = (double)sbx;
                                uint64_t immBits = 0; memcpy(&immBits, &immD, 8);
                                e_imm64(b, 1, immBits);
                                e_fmov_d_x(b, 1, 1);
                            }
                            if (op2 == CH_OP_ADD) e_fadd(b, dstD, dL, 1);
                            else if (op2 == CH_OP_SUB) e_fsub(b, dstD, dL, 1);
                            else e_fmul(b, dstD, dL, 1);
                            jit_loop_store_d(jc, b, L, a2, dstD, bailIdx);
                        }
                    } else {
                        /* Bitwise op with immediate (e.g. `var i0 = x | 0;` directly into GP int reg!) */
                        uint32_t wSrc = 9u;
                        if (jit_tb_is_int_hw(L->regToD[b2])) {
                            wSrc = jit_tb_gp(L->regToD[b2]);
                        } else {
                            uint32_t dL = jit_loop_load_d(jc, b, L, b2, 0, bailIdx);
                            e_fjcvtzs(b, 9, dL);
                        }
                        uint32_t uimm = (uint32_t)(int32_t)sbx;
                        if (jit_tb_is_int_hw(L->regToD[a2])) {
                            uint32_t xDst = jit_tb_gp(L->regToD[a2]);
                            if (op2 == CH_OP_SHL) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_lsl32(b, xDst, wSrc, sh); else e_mov32(b, xDst, wSrc);
                                e_sxtw(b, xDst, xDst);
                            } else if (op2 == CH_OP_SHR) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_asr32(b, xDst, wSrc, sh); else e_mov32(b, xDst, wSrc);
                                e_sxtw(b, xDst, xDst);
                            } else if (op2 == CH_OP_USHR) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_lsr32(b, xDst, wSrc, sh); else e_mov32(b, xDst, wSrc);
                            } else if (op2 == CH_OP_BIT_OR && uimm == 0u) {
                                e_sxtw(b, xDst, wSrc);
                            } else if (op2 == CH_OP_BIT_AND && jit_mask_bits(uimm) > 0u) {
                                e_and32_mask_bits(b, xDst, wSrc, jit_mask_bits(uimm));
                            } else {
                                e_imm32(b, 10, uimm);
                                if (op2 == CH_OP_BIT_AND) e_and32_reg(b, xDst, wSrc, 10);
                                else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, xDst, wSrc, 10);
                                else e_eor32_reg(b, xDst, wSrc, 10);
                                e_sxtw(b, xDst, xDst);
                            }
                        } else {
                            uint32_t dstD = jit_tb_dst_d(L, a2);
                            if (op2 == CH_OP_SHL) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_lsl32(b, 9, wSrc, sh); else if (wSrc != 9u) e_mov32(b, 9, wSrc);
                                e_scvtf_d_w(b, dstD, 9);
                            } else if (op2 == CH_OP_SHR) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_asr32(b, 9, wSrc, sh); else if (wSrc != 9u) e_mov32(b, 9, wSrc);
                                e_scvtf_d_w(b, dstD, 9);
                            } else if (op2 == CH_OP_USHR) {
                                uint32_t sh = uimm & 31u;
                                if (sh) e_lsr32(b, 9, wSrc, sh); else if (wSrc != 9u) e_mov32(b, 9, wSrc);
                                e_ucvtf_d_w(b, dstD, 9);
                            } else {
                                if (op2 == CH_OP_BIT_OR && uimm == 0u) {
                                    e_scvtf_d_w(b, dstD, wSrc);
                                } else {
                                    e_imm32(b, 10, uimm);
                                    if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 9, wSrc, 10);
                                    else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 9, wSrc, 10);
                                    else e_eor32_reg(b, 9, wSrc, 10);
                                    e_scvtf_d_w(b, dstD, 9);
                                }
                            }
                            jit_loop_store_d(jc, b, L, a2, dstD, bailIdx);
                        }
                    }
                    p += 2u;
                    continue;
                }
            }
        }

        /* Fused CMP + JMP_FALSE / JMP_TRUE */
        if (op >= CH_OP_LT && op <= CH_OP_STRICT_NEQ &&
            p + 1u <= L->backPc && !isTarget[p + 1u] &&
            ((canon[p + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[p + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
            ((canon[p + 1u] >> 8) & 0xFFu) == a &&
            jit_cmp_jmp_dead(canon, jc->codeLen, jc->hasTry, p + 1u, a)) {
            uint32_t w2 = canon[p + 1u];
            uint32_t jmpOp = w2 & 0xFFu;
            int32_t jSbx = (int32_t)(int16_t)(w2 >> 16);
            uint32_t tgtPc = (uint32_t)((int32_t)(p + 1u) + 1 + jSbx);
            uint32_t bailIdx = GET_BAIL(p);
            if (jit_tb_is_int_hw(L->regToD[rb]) && jit_tb_is_int_hw(L->regToD[rc])) {
                e_cmp64(b, jit_tb_gp(L->regToD[rb]), jit_tb_gp(L->regToD[rc]));
                uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_icmp_false_cond(op) : jit_icmp_true_cond(op);
                if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
            } else {
                uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                e_fcmp(b, dL, dR);
                uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op) : jit_fcmp_true_cond(op);
                if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(cond, tgtPc);
                else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
            }
            p += 2u;
            continue;
        }

        uint32_t bailIdx = GET_BAIL(p);
        switch (op) {
            case CH_OP_NOP: break;
            case CH_OP_LOAD_INT: {
                if (jit_tb_is_int_hw(L->regToD[a])) {
                    e_imm64(b, jit_tb_gp(L->regToD[a]), (uint64_t)(int64_t)sbx);
                } else {
                    double immD = (double)sbx;
                    uint64_t bits = 0; memcpy(&bits, &immD, 8);
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    if (sbx == 0) e_fmov_d_x(b, dstD, R_ZR);
                    else if (sbx == 1) e_fmov_d_1(b, dstD);
                    else { e_imm64(b, 0, bits); e_fmov_d_x(b, dstD, 0); }
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_LOAD_CONST: {
                int64_t iv = 0;
                if (jit_tb_is_int_hw(L->regToD[a]) && jit_is_exact_int_const(fm, bx, &iv)) {
                    e_imm64(b, jit_tb_gp(L->regToD[a]), (uint64_t)iv);
                } else {
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    e_ldrd(b, dstD, R_CONSTS, bx * 8u);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_MOVE: {
                if (a != rb) {
                    if (jit_tb_is_int_hw(L->regToD[a]) && jit_tb_is_int_hw(L->regToD[rb])) {
                        e_mov64(b, jit_tb_gp(L->regToD[a]), jit_tb_gp(L->regToD[rb]));
                    } else {
                        uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                        jit_loop_store_d(jc, b, L, a, dS, bailIdx);
                    }
                }
                break;
            }
            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: {
                if (op != CH_OP_DIV && jit_tb_is_int_hw(L->regToD[a]) &&
                    jit_tb_is_int_hw(L->regToD[rb]) && jit_tb_is_int_hw(L->regToD[rc])) {
                    uint32_t xL = jit_tb_gp(L->regToD[rb]);
                    uint32_t xR = jit_tb_gp(L->regToD[rc]);
                    uint32_t xDst = jit_tb_gp(L->regToD[a]);
                    if (op == CH_OP_ADD || op == CH_OP_SUB) {
                        if (op == CH_OP_ADD) e_add64_reg(b, 0, xL, xR);
                        else e_sub64_reg(b, 0, xL, xR);
                        jit_int_check_52(jc, b, 0, bailIdx);
                    } else {
                        e_smulh(b, 9, xL, xR);
                        e_mul64(b, 0, xL, xR);
                        e_asr64(b, 10, 0, 63);
                        e_cmp64(b, 9, 10);
                        uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                        jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                        jit_int_check_52(jc, b, 0, bailIdx);
                        uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                        e_orr64_reg(b, 9, xL, xR);
                        e_cmp64(b, 9, R_ZR);
                        uint32_t brNegZ = e_bcond_raw(b, A64_LT, 0);
                        jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailIdx);
                        patch_b19_local(b, brNz, b->len);
                    }
                    e_mov64(b, xDst, 0);
                } else {
                    uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                    uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    if (op == CH_OP_ADD) e_fadd(b, dstD, dL, dR);
                    else if (op == CH_OP_SUB) e_fsub(b, dstD, dL, dR);
                    else if (op == CH_OP_MUL) e_fmul(b, dstD, dL, dR);
                    else e_fdiv(b, dstD, dL, dR);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                uint32_t wL = 9u, wR = 10u;
                if (jit_tb_is_int_hw(L->regToD[rb])) wL = jit_tb_gp(L->regToD[rb]);
                else { uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx); e_fjcvtzs(b, 9, dL); }
                if (jit_tb_is_int_hw(L->regToD[rc])) wR = jit_tb_gp(L->regToD[rc]);
                else { uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx); e_fjcvtzs(b, 10, dR); }
                if (jit_tb_is_int_hw(L->regToD[a])) {
                    uint32_t xDst = jit_tb_gp(L->regToD[a]);
                    if (op == CH_OP_BIT_AND)      { e_and32_reg(b, xDst, wL, wR); e_sxtw(b, xDst, xDst); }
                    else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, xDst, wL, wR); e_sxtw(b, xDst, xDst); }
                    else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, xDst, wL, wR); e_sxtw(b, xDst, xDst); }
                    else if (op == CH_OP_SHL)     { e_lslv32(b, xDst, wL, wR);    e_sxtw(b, xDst, xDst); }
                    else if (op == CH_OP_SHR)     { e_asrv32(b, xDst, wL, wR);    e_sxtw(b, xDst, xDst); }
                    else                          { e_lsrv32(b, xDst, wL, wR); }
                } else {
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    if (op == CH_OP_BIT_AND)      { e_and32_reg(b, 9, wL, wR); e_scvtf_d_w(b, dstD, 9); }
                    else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, 9, wL, wR); e_scvtf_d_w(b, dstD, 9); }
                    else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, 9, wL, wR); e_scvtf_d_w(b, dstD, 9); }
                    else if (op == CH_OP_SHL)     { e_lslv32(b, 9, wL, wR);    e_scvtf_d_w(b, dstD, 9); }
                    else if (op == CH_OP_SHR)     { e_asrv32(b, 9, wL, wR);    e_scvtf_d_w(b, dstD, 9); }
                    else                          { e_lsrv32(b, 9, wL, wR);    e_ucvtf_d_w(b, dstD, 9); }
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_NEG: {
                if (jit_tb_is_int_hw(L->regToD[a]) && jit_tb_is_int_hw(L->regToD[rb])) {
                    uint32_t xS = jit_tb_gp(L->regToD[rb]);
                    uint32_t brZero = e_cbz64_raw(b, xS, 0);
                    jc_add_fixup(jc, 0, brZero, FIX_BC19, TGT_COLD, bailIdx);
                    e_sub64_reg(b, 0, R_ZR, xS);
                    jit_int_check_52(jc, b, 0, bailIdx);
                    e_mov64(b, jit_tb_gp(L->regToD[a]), 0);
                } else {
                    uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    e_fneg(b, dstD, dS);
                    e_fcmp(b, dstD, dstD);
                    uint32_t brOk = e_bcond_raw(b, A64_VC, 0);
                    e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                    e_fmov_d_x(b, dstD, 0);
                    patch_b19_local(b, brOk, b->len);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_BIT_NOT: {
                uint32_t wS = 9u;
                if (jit_tb_is_int_hw(L->regToD[rb])) wS = jit_tb_gp(L->regToD[rb]);
                else { uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx); e_fjcvtzs(b, 9, dS); }
                if (jit_tb_is_int_hw(L->regToD[a])) {
                    uint32_t xDst = jit_tb_gp(L->regToD[a]);
                    e_mvn32(b, xDst, wS);
                    e_sxtw(b, xDst, xDst);
                } else {
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    e_mvn32(b, 9, wS);
                    e_scvtf_d_w(b, dstD, 9);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_INC_REG:
            case CH_OP_DEC_REG: {
                if (jit_tb_is_int_hw(L->regToD[a])) {
                    uint32_t xR = jit_tb_gp(L->regToD[a]);
                    if (ivSafe52[a]) {
                        if (op == CH_OP_INC_REG) e_add64_imm(b, xR, xR, 1);
                        else e_sub64_imm(b, xR, xR, 1);
                    } else {
                        if (op == CH_OP_INC_REG) e_add64_imm(b, 0, xR, 1);
                        else e_sub64_imm(b, 0, xR, 1);
                        jit_int_check_52(jc, b, 0, bailIdx);
                        e_mov64(b, xR, 0);
                    }
                } else {
                    uint32_t dS = jit_loop_load_d(jc, b, L, a, 0, bailIdx);
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    e_fmov_d_1(b, 1);
                    if (op == CH_OP_INC_REG) e_fadd(b, dstD, dS, 1);
                    else e_fsub(b, dstD, dS, 1);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_GET_UPVAL: {
                int hw = jit_find_hoist_upval(L, rb, 0u);
                if (hw >= 0) {
                    if (jit_tb_is_int_hw((int8_t)hw)) {
                        uint32_t xUpv = jit_tb_gp((int8_t)hw);
                        if (jit_tb_is_int_hw(L->regToD[a])) {
                            uint32_t xDst = jit_tb_gp(L->regToD[a]);
                            if (xDst != xUpv) e_mov64(b, xDst, xUpv);
                        } else {
                            uint32_t dstD = jit_tb_dst_d(L, a);
                            e_scvtf_d_x(b, dstD, xUpv);
                            jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                        }
                    } else {
                        jit_loop_store_d(jc, b, L, a, (uint32_t)hw, bailIdx);
                    }
                } else {
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    if (jit_tb_is_int_hw(L->regToD[a])) {
                        jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                        e_mov64(b, jit_tb_gp(L->regToD[a]), 0);
                    } else {
                        uint32_t dstD = jit_tb_dst_d(L, a);
                        jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                        jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                    }
                }
                break;
            }
            case CH_OP_LOAD_CELL: {
                e_load_reg(b, 9, rb);
                e_lsr64(b, 10, 9, 48);
                e_cmp32_val(b, 10, 0xFFFFu, 0);
                uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, bailIdx);
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr32(b, 9, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                e_cmp32_imm(b, 9, CH_SV_EMPTY);
                uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailIdx);
                if (jit_tb_is_int_hw(L->regToD[a])) {
                    jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                    e_mov64(b, jit_tb_gp(L->regToD[a]), 0);
                } else {
                    uint32_t dstD = jit_tb_dst_d(L, a);
                    jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                    jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                }
                break;
            }
            case CH_OP_GET_LENGTH: {
                int8_t ai = L->regToArr[rb];
                if (ai >= 0) {
                    uint32_t rLen = (ai == 0) ? 14u : (ai == 1) ? 15u : (ai == 2) ? 5u : 8u;
                    if (jit_tb_is_int_hw(L->regToD[a])) {
                        e_mov32(b, jit_tb_gp(L->regToD[a]), rLen);
                    } else if (ai == 0 || ai == 1) {
                        jit_loop_store_d(jc, b, L, a, (ai == 0) ? 30u : 31u, bailIdx);
                    } else {
                        uint32_t dstD = jit_tb_dst_d(L, a);
                        e_ucvtf_d_w(b, dstD, rLen);
                        jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                    }
                } else {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                }
                break;
            }
            case CH_OP_GET_ELEM: {
                int8_t ai = L->regToArr[rb];
                if (ai < 0) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                    break;
                }
                uint32_t rPtr = (ai == 0) ? R_ARR0 : (ai == 1) ? R_ARR1 : (ai == 2) ? 4u : 7u;
                uint32_t rLen = (ai == 0) ? 14u    : (ai == 1) ? 15u    : (ai == 2) ? 5u : 8u;
                uint32_t dstD = jit_tb_dst_d(L, a);
                uint32_t xIdx;
                if (jit_tb_is_int_hw(L->regToD[rc])) {
                    xIdx = jit_tb_gp(L->regToD[rc]);
                    if (!bceSkip[p - L->hdrPc]) {
                        e_cmp64(b, xIdx, rLen);
                        uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);
                    }
                } else {
                    uint32_t dKey = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                    xIdx = 11u;
                    e_fjcvtzs(b, 11, dKey);
                    uint32_t brKey = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brKey, FIX_BC19, TGT_COLD, bailIdx);
                    e_cmp32(b, 11, rLen);
                    uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);
                }

                /* Ultra-tight PACKED_DOUBLE inline path (w16 == 0 means ALL arrays are PACKED_DOUBLE!) */
                uint32_t coldKindIdx = jc->coldB.len;
                uint32_t brNotAllPD = e_cbnz32_raw(b, 16, 0);
                jc_add_fixup(jc, 0, brNotAllPD, FIX_BC19, TGT_COLD, coldKindIdx);
                e_ldrd_idx(b, dstD, rPtr, xIdx);

                /* Cold handler in coldB: unpack 4-bit kind nibble for arr[ai] from w16 */
                JitBuf *cb = &jc->coldB;
                if (ai == 0) {
                    e_and32_mask_bits(cb, 10, 16, 4);
                } else {
                    e_lsr32(cb, 10, 16, (uint32_t)ai * 4u);
                    e_and32_mask_bits(cb, 10, 10, 4);
                }
                uint32_t brNotPD = e_cbnz32_raw(cb, 10, 0);
                e_ldrd_idx(cb, dstD, rPtr, xIdx);
                uint32_t brDone0 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotPD, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(cb, A64_NE, 0);
                e_ldr8_idx(cb, 9, rPtr, xIdx);
                e_ucvtf_d_w(cb, dstD, 9);
                uint32_t brDone1 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotU8, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(cb, A64_NE, 0);
                e_ldr32_idx(cb, 9, rPtr, xIdx);
                e_scvtf_d_w(cb, dstD, 9);
                uint32_t brDone2 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotI32, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(cb, A64_NE, 0);
                e_ldrd_idx(cb, dstD, rPtr, xIdx);
                e_fcmp(cb, dstD, dstD);
                uint32_t brF64Ok = e_bcond_raw(cb, A64_VC, 0);
                e_imm64(cb, 9, CH_CANONICAL_NAN_BITS);
                e_fmov_d_x(cb, dstD, 9);
                patch_b19_local(cb, brF64Ok, cb->len);
                uint32_t brDone3 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotF64, cb->len);
                e_ldr32_idx(cb, 9, rPtr, xIdx);
                jit_dbl_unpack_sv_w9_stream(jc, cb, 1u, dstD, bailIdx);

                uint32_t coldDone = cb->len;
                patch_b26_local(cb, brDone0, coldDone);
                patch_b26_local(cb, brDone1, coldDone);
                patch_b26_local(cb, brDone2, coldDone);
                patch_b26_local(cb, brDone3, coldDone);
                uint32_t brColdBack = e_b_raw(cb, 0);
                jc_add_fixup(jc, 1, brColdBack, FIX_B26, TGT_MAIN, b->len);

                jit_loop_store_d(jc, b, L, a, dstD, bailIdx);
                break;
            }
            case CH_OP_SET_ELEM: {
                int8_t ai = L->regToArr[a];
                if (ai < 0) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                    break;
                }
                uint32_t rPtr = (ai == 0) ? R_ARR0 : (ai == 1) ? R_ARR1 : (ai == 2) ? 4u : 7u;
                uint32_t rLen = (ai == 0) ? 14u    : (ai == 1) ? 15u    : (ai == 2) ? 5u : 8u;
                uint32_t dVal = jit_loop_load_d(jc, b, L, rc, 0, bailIdx);
                uint32_t xIdx;
                if (jit_tb_is_int_hw(L->regToD[rb])) {
                    xIdx = jit_tb_gp(L->regToD[rb]);
                    if (!bceSkip[p - L->hdrPc]) {
                        e_cmp64(b, xIdx, rLen);
                        uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);
                    }
                } else {
                    uint32_t dKey = jit_loop_load_d(jc, b, L, rb, 1, bailIdx);
                    xIdx = 11u;
                    e_fjcvtzs(b, 11, dKey);
                    uint32_t brKey = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brKey, FIX_BC19, TGT_COLD, bailIdx);
                    e_cmp32(b, 11, rLen);
                    uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);
                }

                /* Ultra-tight PACKED_DOUBLE inline path (w16 == 0 means ALL arrays are PACKED_DOUBLE!) */
                uint32_t coldKindIdx = jc->coldB.len;
                uint32_t brNotAllPD = e_cbnz32_raw(b, 16, 0);
                jc_add_fixup(jc, 0, brNotAllPD, FIX_BC19, TGT_COLD, coldKindIdx);
                e_strd_idx(b, dVal, rPtr, xIdx);

                /* Cold handler in coldB (must NOT touch x2..x8, x12..x16, x21, x24!) */
                JitBuf *cb = &jc->coldB;
                if (ai == 0) {
                    e_and32_mask_bits(cb, 10, 16, 4);
                } else {
                    e_lsr32(cb, 10, 16, (uint32_t)ai * 4u);
                    e_and32_mask_bits(cb, 10, 10, 4);
                }
                uint32_t brNotPD = e_cbnz32_raw(cb, 10, 0);
                e_strd_idx(cb, dVal, rPtr, xIdx);
                uint32_t brDone0 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotPD, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(cb, A64_NE, 0);
                e_fjcvtzs(cb, 9, dVal);
                e_str8_idx(cb, 9, rPtr, xIdx);
                uint32_t brDone1 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotU8, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(cb, A64_NE, 0);
                e_fjcvtzs(cb, 9, dVal);
                e_str32_idx(cb, 9, rPtr, xIdx);
                uint32_t brDone2 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotI32, cb->len);
                e_cmp32_imm(cb, 10, JIT_AKIND_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(cb, A64_NE, 0);
                e_strd_idx(cb, dVal, rPtr, xIdx);
                uint32_t brDone3 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotF64, cb->len);
                e_ldr32_idx(cb, 9, rPtr, xIdx);
                e_cmp32_imm(cb, 9, CH_SV_EMPTY);
                uint32_t brHole = e_bcond_raw(cb, A64_EQ, 0);
                jc_add_fixup(jc, 1, brHole, FIX_BC19, TGT_COLD, bailIdx);
                e_fjcvtzs(cb, 9, dVal);
                uint32_t brNi = e_bcond_raw(cb, A64_NE, 0);
                jc_add_fixup(jc, 1, brNi, FIX_BC19, TGT_COLD, bailIdx);
                e_lsl32(cb, 10, 9, 3);
                e_asr32(cb, 0, 10, 3);
                e_cmp32(cb, 9, 0);
                uint32_t brRng = e_bcond_raw(cb, A64_NE, 0);
                jc_add_fixup(jc, 1, brRng, FIX_BC19, TGT_COLD, bailIdx);
                e_orr32_3(cb, 10, 10);
                e_str32_idx(cb, 10, rPtr, xIdx);

                uint32_t coldDone = cb->len;
                patch_b26_local(cb, brDone0, coldDone);
                patch_b26_local(cb, brDone1, coldDone);
                patch_b26_local(cb, brDone2, coldDone);
                patch_b26_local(cb, brDone3, coldDone);
                uint32_t brColdBack = e_b_raw(cb, 0);
                jc_add_fixup(jc, 1, brColdBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                if (jit_tb_is_int_hw(L->regToD[rb]) && jit_tb_is_int_hw(L->regToD[rc])) {
                    e_cmp64(b, jit_tb_gp(L->regToD[rb]), jit_tb_gp(L->regToD[rc]));
                    e_imm64(b, 9, CH_ETAG_TRUE);
                    e_imm64(b, 10, CH_ETAG_FALSE);
                    e_csel64(b, 0, 9, 10, jit_icmp_true_cond(op));
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                    uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                    e_fcmp(b, dL, dR);
                    e_imm64(b, 9, CH_ETAG_TRUE);
                    e_imm64(b, 10, CH_ETAG_FALSE);
                    e_csel64(b, 0, 9, 10, jit_fcmp_true_cond(op));
                    e_store_reg(b, 0, a);
                }
                break;
            }
            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: {
                uint32_t tgtPc = (uint32_t)((int32_t)p + 1 + sbx);
                e_load_reg(b, 0, a);
                e_imm64(b, 9, CH_ETAG_TRUE);
                e_imm64(b, 10, CH_ETAG_FALSE);
                e_cmp64(b, 0, 9);
                uint32_t brIsT = e_bcond_raw(b, A64_EQ, 0);
                e_cmp64(b, 0, 10);
                uint32_t brNotB = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotB, FIX_BC19, TGT_COLD, bailIdx);
                if (op == CH_OP_JMP_FALSE) {
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(0xFFu, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                    patch_b19_local(b, brIsT, b->len);
                } else {
                    uint32_t brFall = e_b_raw(b, 0);
                    patch_b19_local(b, brIsT, b->len);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) EMIT_EXIT_BRANCH(0xFFu, tgtPc);
                    else if (specBrCount < 256u) specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                    patch_b26_local(b, brFall, b->len);
                }
                break;
            }
            case CH_OP_JMP: {
                uint32_t tgtPc = (uint32_t)((int32_t)p + 1 + sbx);
                if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                    EMIT_EXIT_BRANCH(0xFFu, tgtPc);
                } else if (specBrCount < 256u) {
                    specBrs[specBrCount++] = (SpecBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                }
                break;
            }
            default: {
                uint32_t brBail = e_b_raw(b, 0);
                jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                break;
            }
        }
        p += jit_insn_words(w);
    }

    jit_loop_spill_all(b, L);
    uint32_t brSpecFallOut = e_b_raw(b, 0);
    jc_add_fixup(jc, 0, brSpecFallOut, FIX_B26, TGT_PC, L->backPc + 1u);

    for (uint32_t i = 0; i < specBrCount; i++) {
        uint32_t dstOff = specPcOff[specBrs[i].dstPc - L->hdrPc];
        if (dstOff == 0xFFFFFFFFu) { jc->fail = 1; break; }
        if (specBrs[i].kind == FIX_B26) patch_b26_local(b, specBrs[i].srcIdx, dstOff);
        else patch_b19_local(b, specBrs[i].srcIdx, dstOff);
    }

    uint32_t genericHdrOff = b->len;
    for (uint32_t i = 0; i < preFailCount; i++) {
        patch_b19_local(b, preFailBr[i], genericHdrOff);
    }

    free(specPcOff);
    free(bailStubCold);
    free(bceSkip);
    #undef GET_BAIL
    #undef EMIT_EXIT_BRANCH
}

/* -------------------------------------------------------------------------
 * Dynamic GC-Safe Polymorphic 4-Entry PICs + Inline Mega-Cache Emitters
 * ------------------------------------------------------------------------- */

_Static_assert(sizeof(ChPicEntry) == 16, "ChPicEntry size");
_Static_assert(sizeof(ChPic4) == 64, "ChPic4 size");
_Static_assert(sizeof(ChMegaGetEntry) == 24, "ChMegaGetEntry size");

/* Helper: walk `hops` prototype links from heap offset in `wReg` (uses scratch `wCnt`).
 * Jumps to `coldIdx` if any intermediate prototype is 0. */
static void e_walk_proto_hops(JitCtx *jc, JitBuf *b, uint32_t wReg, uint32_t wCnt, uint32_t coldIdx) {
    uint8_t st = (b == &jc->coldB) ? 1u : 0u;
    uint32_t brDone = e_cbz32_raw(b, wCnt, 0);
    uint32_t loopTop = b->len;
    e_add64_uxtw(b, wReg, R_CAGE, wReg, 0);
    e_ldr32(b, wReg, wReg, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brZero = e_cbz32_raw(b, wReg, 0);
    jc_add_fixup(jc, st, brZero, FIX_BC19, TGT_COLD, coldIdx);
    e_sub32_imm(b, wCnt, wCnt, 1);
    e_cbnz32_raw(b, wCnt, (int32_t)loopTop - (int32_t)b->len);
    patch_b19_local(b, brDone, b->len);
}

/* Forward declarations for helpers defined below */
static void e_emit_truthy_test(
    JitCtx *jc, JitBuf *b, uint32_t coldIdx,
    uint32_t outTrue[8], uint32_t *outTrueCnt,
    uint32_t outFalse[8], uint32_t *outFalseCnt
);
static void e_emit_eq_test(
    JitCtx *jc, JitBuf *b, int isStrict, uint32_t coldIdx,
    uint32_t outEq[8], uint32_t *outEqCnt,
    uint32_t outNe[8], uint32_t *outNeCnt
);
static void e_emit_instanceof_test(
    JitCtx *jc, JitBuf *b, uint32_t coldIdx,
    uint32_t outTrue[4], uint32_t *outTrueCnt,
    uint32_t outFalse[4], uint32_t *outFalseCnt
);
int32_t chamois_jit_compile_fn(ChVmState *vm, uint32_t fnId);

static void jit_emit_get_prop_pic(
    JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t objReg,
    uint32_t atomId, uint32_t icIdx, int useBbObj, int populateBbObj,
    const ChFuncMeta *fm, const ChVmState *vm
) {
    /* Cold miss stub emitted FIRST so nested unpack cold stubs never alias coldIdx */
    uint32_t coldIdx = jc->coldB.len;
    e_mov64(&jc->coldB, 0, R_VM);
    e_mov64(&jc->coldB, 1, R_FP);
    e_load_reg(&jc->coldB, 2, objReg);
    e_imm32(&jc->coldB, 3, atomId);
    e_imm64(&jc->coldB, 4, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
    e_add64_imm(&jc->coldB, 5, R_SP, jc->scratch0Off);
    e_call_helper(&jc->coldB, (uint32_t)offsetof(ChJitHelpers, getProp));
    e_check_status_cold(jc, &jc->coldB, 1);
    e_ldr64(&jc->coldB, 0, R_SP, jc->scratch0Off);
    e_store_reg(&jc->coldB, 0, dst);
    uint32_t brBack = e_b_raw(&jc->coldB, 0);

    if (fm->ics == NULL || icIdx >= fm->numIcs) {
        uint32_t brCold = e_b_raw(b, 0);
        jc_add_fixup(jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
        jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
        return;
    }

    /* Optional cold fast path for CH_CELL_CLOSURE (0xFFFD): .prototype and CH_PIC_FN_OWN_INLINE
     * (e.g. Vector.prototype, Strength.stronger, Strength.REQUIRED). Zero mainB bloat! */
    uint32_t clProtoCold = 0, clOwnCold = 0;
    uint32_t clProtoBack = 0, clOwnToUnpack = 0;
    int hasClProto = 0, hasClOwn = 0;
    uint32_t clOwnShape = 0, clOwnSlot = 0;
    {
        const ChPic4 *pic = &fm->ics[icIdx];
        if (pic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
            for (uint32_t k = 0; k < 4u; k++) {
                const ChPicEntry e = pic->entries[k];
                uint32_t ek = e.kindEpoch & 0xFFu;
                if (ek == CH_PIC_EMPTY) break;
                if ((e.kindEpoch >> 8) != vm->picEpoch) continue;
                if (ek == CH_PIC_CLOSURE_PROTOTYPE && !hasClProto) {
                    hasClProto = 1;
                } else if (ek == CH_PIC_FN_OWN_INLINE && e.shapeId != 0u && e.slot < 256u && !hasClOwn) {
                    hasClOwn = 1; clOwnShape = e.shapeId; clOwnSlot = e.slot;
                }
            }
        }
    }
    if (hasClProto || hasClOwn) {
        JitBuf *cb = &jc->coldB;
        uint32_t clEntry = cb->len;
        if (jc->hasBbObjCache && populateBbObj) e_mov64(cb, 21, R_ZR);
        e_cmp32_val(cb, 9, 0xFFFDu, 10);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_mov32(cb, 9, 0);
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 10, R_CAGE, 9, 0); /* x10 = ChClosureCell* */
        if (hasClProto) {
            clProtoCold = clEntry;
            e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
            e_tst32_0x80(cb, 9); /* CH_FLAG_NON_CTOR */
            e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
            e_ldr32(cb, 9, 10, (uint32_t)offsetof(ChClosureCell, env));
            e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
            e_add64_uxtw(cb, 11, R_CAGE, 9, 0);
            e_ldr8(cb, 11, 11, (uint32_t)offsetof(ChCellHeader, kind));
            e_cmp32_imm(cb, 11, CH_CELL_CLOSURE);
            e_bcond_raw(cb, A64_EQ, (int32_t)coldIdx - (int32_t)cb->len);
            e_mov32(cb, 0, 9);
            e_movk64(cb, 0, 0xFFFEu, 3);
            e_store_reg(cb, 0, dst);
            clProtoBack = e_b_raw(cb, 0);
        } else {
            clOwnCold = clEntry;
            e_ldr32(cb, 9, 10, (uint32_t)offsetof(ChClosureCell, pad));
            e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
            e_add64_uxtw(cb, 10, R_CAGE, 9, 0); /* x10 = ownProps ChObjectCell* */
            e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
            e_cmp32_imm(cb, 9, CH_CELL_OBJECT);
            e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
            e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
            e_cmp32_val(cb, 11, clOwnShape, 9);
            e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
            /* CH_PIC_FN_OWN_INLINE slot can be inline (< header.aux) or in overflow (slot - header.aux)! */
            e_ldr16(cb, 11, 10, (uint32_t)offsetof(ChCellHeader, aux));
            e_imm32(cb, 9, clOwnSlot);
            e_cmp32(cb, 9, 11);
            uint32_t brOvf = e_bcond_raw(cb, A64_HS, 0);
            e_ldr32(cb, 0, 10, (uint32_t)sizeof(ChObjectCell) + clOwnSlot * 4u);
            uint32_t brCheckEmpty = e_b_raw(cb, 0);
            patch_b19_local(cb, brOvf, cb->len);
            e_sub64_reg(cb, 9, 9, 11); /* w9 = oi = slot - aux */
            e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChObjectCell, overflow));
            e_cbz32_raw(cb, 11, (int32_t)coldIdx - (int32_t)cb->len);
            e_add64_uxtw(cb, 10, R_CAGE, 11, 0);
            e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChSmallValueArrayCell, len));
            e_cmp32(cb, 9, 11);
            e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
            e_add64_imm(cb, 10, 10, (uint32_t)sizeof(ChSmallValueArrayCell));
            e_ldr32_idx(cb, 0, 10, 9);
            patch_b26_local(cb, brCheckEmpty, cb->len);
            e_cmp32_imm(cb, 0, CH_SV_EMPTY);
            e_bcond_raw(cb, A64_EQ, (int32_t)coldIdx - (int32_t)cb->len);
            clOwnToUnpack = e_b_raw(cb, 0);
        }
    }

    /* Guard obj is non-null CH_CELL_OBJECT (or reuse intra-BB cached x21/w24 in 3 insns!) */
    uint32_t notObjTarget = hasClProto ? clProtoCold : (hasClOwn ? clOwnCold : coldIdx);
    if (useBbObj) {
        JitBuf *cb = &jc->coldB;
        uint32_t bbReloadCold = cb->len;
        e_load_reg(cb, 0, objReg);
        e_lsr64(cb, 9, 0, 48);
        e_cmp32_val(cb, 9, 0xFFFEu, 10);
        e_bcond_raw(cb, A64_NE, (int32_t)notObjTarget - (int32_t)cb->len);
        e_mov32(cb, 9, 0);
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 10, R_CAGE, 9, 0);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 9, CH_CELL_OBJECT);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
        if (populateBbObj) {
            e_mov64(cb, 21, 10);
            e_mov32(cb, 24, 11);
        }
        uint32_t brReloadOk = e_b_raw(cb, 0);

        uint32_t brNeedReload = e_cbz64_raw(b, 21, 0);
        jc_add_fixup(jc, 0, brNeedReload, FIX_BC19, TGT_COLD, bbReloadCold);
        e_mov64(b, 10, 21);
        e_mov32(b, 11, 24);
        jc_add_fixup(jc, 1, brReloadOk, FIX_B26, TGT_MAIN, b->len);
    } else {
        e_load_reg(b, 0, objReg);
        e_lsr64(b, 9, 0, 48);
        e_cmp32_val(b, 9, 0xFFFEu, 10);
        uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brNotObj, FIX_BC19, TGT_COLD, notObjTarget);
        e_mov32(b, 9, 0);
        uint32_t brNullOff = e_cbz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brNullOff, FIX_BC19, TGT_COLD, coldIdx);
        e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = objPtr */
        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
        uint32_t brNotCell = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brNotCell, FIX_BC19, TGT_COLD, coldIdx);
        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w11 = obj shapeId */
        if (populateBbObj) {
            e_mov64(b, 21, 10);
            e_mov32(b, 24, 11);
        }
    }

    /* Hybrid baked fast path: CH_PIC_OWN_INLINE shape->slot mappings are immutable (LLP 0003)
     * and do not depend on picEpoch. When warmed, keep ONLY the baked check + load + unpack in
     * mainB and split the entire dynamic entries[0..3] + megaGetCache fallback into coldB! */
    uint32_t bakedShapes[4], bakedSlots[4], bakedCnt = 0;
    {
        const ChPic4 *pic = &fm->ics[icIdx];
        if (pic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
            for (uint32_t k = 0; k < 4u; k++) {
                const ChPicEntry e = pic->entries[k];
                if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                    bakedShapes[bakedCnt] = e.shapeId;
                    bakedSlots[bakedCnt] = e.slot;
                    bakedCnt++;
                }
            }
        }
    }

    int splitDyn = (bakedCnt > 0u) ? 1 : 0;
    JitBuf *db = splitDyn ? &jc->coldB : b;
    uint8_t dStr = splitDyn ? 1u : 0u;
    uint32_t dynGetCold = db->len;
    uint32_t bakedHits[4];
    uint32_t bakedHitCnt = 0;

    if (bakedCnt == 1u) {
        /* Monomorphic OWN_INLINE: falls straight through into unpackBlk with ZERO taken branches! */
        e_cmp32_val(b, 11, bakedShapes[0], 9);
        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, dynGetCold);
        e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + bakedSlots[0] * 4u);
    } else if (bakedCnt > 1u) {
        for (uint32_t k = 0; k < bakedCnt; k++) {
            e_cmp32_val(b, 11, bakedShapes[k], 9);
            uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
            e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + bakedSlots[k] * 4u);
            bakedHits[bakedHitCnt++] = e_b_raw(b, 0);
            patch_b19_local(b, brMiss, b->len);
        }
        jc_add_fixup(jc, 0, e_b_raw(b, 0), FIX_B26, TGT_COLD, dynGetCold);
    }

    e_ldr32(db, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch)); /* w12 = picEpoch */

    /* Dynamic scan of fm->ics[icIdx].entries[0..3] (survives major GC & late polymorphism!) */
    e_imm64(db, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_add64_imm(db, 17, 14, 64); /* &entries[4] (kept live across foundBlk for proto mismatch retry!) */
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 13, 11);
    uint32_t brFound0 = e_bcond_raw(db, A64_EQ, 0);

    /* Check CH_PIC_MEGA_SENTINEL -> inline vm->megaGetCache own + proto probe (matches ch_mega_get_fast!) */
    e_imm32(db, 9, CH_PIC_MEGA_SENTINEL);
    e_cmp32(db, 13, 9);
    uint32_t brNotMega = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(db, 9, 9, 8);
    e_cmp32(db, 9, 12);
    uint32_t brMegaEp = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMegaEp, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(db, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(db, 9); /* CH_FLAG_ARGUMENTS */
    uint32_t brMegaArgs = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMegaArgs, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(db, 16, R_VM, (uint32_t)offsetof(ChVmState, megaGetCache));
    uint32_t brNoMega = e_cbz64_raw(db, 16, 0);
    jc_add_fixup(jc, dStr, brNoMega, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot)); /* w15 = globalAtom */
    e_imm32(db, 9, 2654435761u);
    e_mul32(db, 9, 11, 9);
    e_imm32(db, 13, 2246822519u);
    e_mul32(db, 13, 15, 13);
    e_eor32_reg(db, 9, 9, 13);
    e_lsr32(db, 9, 9, 21); /* 0..2047 */
    e_add64_lsl1(db, 9, 9, 9); /* *3 */
    e_lsl64_3(db, 9, 9);       /* *24 */
    e_add64_reg(db, 14, 16, 9); /* x14 = me */
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, shapeId));
    e_cmp32(db, 9, 11);
    uint32_t brMSh = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, atomId));
    e_cmp32(db, 9, 15);
    uint32_t brMAt = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChMegaGetEntry, kindEpoch));
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 12);
    uint32_t brMEp = e_bcond_raw(db, A64_NE, 0);
    e_and32_ff(db, 13, 13);
    e_cmp32_imm(db, 13, CH_PIC_OWN_INLINE);
    uint32_t brMNotOwn = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_add64_imm(db, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMegaHitOwn = e_b_raw(db, 0);
    patch_b19_local(db, brMNotOwn, db->len);
    e_cmp32_imm(db, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brMNotOvf = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brMNoOvf = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brMNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMegaHitOvf = e_b_raw(db, 0);

    /* Secondary megamorphic probe: CH_MEGA_GET_INDEX(sh ^ objProto, globalAtom) for PROTO_*! */
    uint32_t megaProtoBlk = db->len;
    patch_b19_local(db, brMSh, megaProtoBlk);
    patch_b19_local(db, brMAt, megaProtoBlk);
    patch_b19_local(db, brMEp, megaProtoBlk);
    patch_b19_local(db, brMNotOvf, megaProtoBlk);
    e_ldr32(db, 0, 10, (uint32_t)offsetof(ChObjectCell, proto)); /* w0 = objProto */
    jc_add_fixup(jc, dStr, e_cbz32_raw(db, 0, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_eor32_reg(db, 9, 11, 0); /* sh ^ objProto */
    e_imm32(db, 13, 2654435761u);
    e_mul32(db, 9, 9, 13);
    e_imm32(db, 13, 2246822519u);
    e_mul32(db, 13, 15, 13);
    e_eor32_reg(db, 9, 9, 13);
    e_lsr32(db, 9, 9, 21);
    e_add64_lsl1(db, 9, 9, 9);
    e_lsl64_3(db, 9, 9);
    e_add64_reg(db, 14, 16, 9); /* x14 = me (proto) */
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, shapeId));
    e_cmp32(db, 9, 11);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, atomId));
    e_cmp32(db, 9, 15);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, aux));
    e_cmp32(db, 9, 0);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChMegaGetEntry, kindEpoch));
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 12);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(db, 13, 13);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_ldr32(db, 17, 14, (uint32_t)offsetof(ChMegaGetEntry, holderShape));
    e_cmp32_imm(db, 13, CH_PIC_PROTO_INLINE);
    uint32_t brMPNotPI = e_bcond_raw(db, A64_NE, 0);
    e_add64_uxtw(db, 9, R_CAGE, 0, 0);
    e_ldr8(db, 16, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 16, CH_CELL_OBJECT);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 16, 17);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMegaHitPI = e_b_raw(db, 0);

    patch_b19_local(db, brMPNotPI, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brMPNotPD = e_bcond_raw(db, A64_NE, 0);
    e_mov32(db, 9, 0);
    e_lsr32(db, 16, 15, 16);
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr8(db, 16, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 16, CH_CELL_OBJECT);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 16, 17);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMegaHitPD = e_b_raw(db, 0);

    patch_b19_local(db, brMPNotPD, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_OVERFLOW);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(db, 9, 0);
    e_lsr32(db, 16, 15, 16);
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr8(db, 16, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 16, CH_CELL_OBJECT);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 16, 17);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    jc_add_fixup(jc, dStr, e_cbz32_raw(db, 9, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMegaHitPO = e_b_raw(db, 0);

    /* Scan entries[1..3] */
    patch_b19_local(db, brNotMega, db->len);
    uint32_t scanLoop = db->len;
    e_add64_imm(db, 14, 14, 16);
    e_cmp64(db, 14, 17);
    uint32_t brScanEnd = e_bcond_raw(db, A64_EQ, 0);
    jc_add_fixup(jc, dStr, brScanEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 13, 11);
    uint32_t brFoundN = e_bcond_raw(db, A64_EQ, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(db, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(db, (int32_t)scanLoop - (int32_t)db->len);

    /* Found matching entry at x14 */
    uint32_t foundBlk = db->len;
    patch_b19_local(db, brFound0, foundBlk);
    patch_b19_local(db, brFoundN, foundBlk);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 12);
    uint32_t brBadEp = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(db, 13, 13);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    /* CH_PIC_OWN_INLINE (1) */
    e_cmp32_imm(db, 13, CH_PIC_OWN_INLINE);
    uint32_t brNotOwn = e_bcond_raw(db, A64_NE, 0);
    e_add64_imm(db, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitOwn = e_b_raw(db, 0);

    /* CH_PIC_OWN_OVERFLOW (2) */
    patch_b19_local(db, brNotOwn, db->len);
    e_cmp32_imm(db, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brNotOvf = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brNoOvf = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitOvf = e_b_raw(db, 0);

    /* CH_PIC_PROTO_INLINE (3) */
    patch_b19_local(db, brNotOvf, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_INLINE);
    uint32_t brNotPI = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPIZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPIZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPI = e_b_raw(db, 0);

    /* CH_PIC_PROTO_DEEP_INLINE (22) */
    patch_b19_local(db, brNotPI, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brNotPD = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPDZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPDZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_lsr32(db, 16, 15, 16); /* hops */
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPD = e_b_raw(db, 0);

    /* CH_PIC_PROTO_OVERFLOW (23) */
    patch_b19_local(db, brNotPD, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brNotPO = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPOZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPOZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_lsr32(db, 16, 15, 16); /* hops */
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr32(db, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brPONoOvf = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPO = e_b_raw(db, 0);

    /* CH_PIC_PROTO_ABSENT (17) */
    patch_b19_local(db, brNotPO, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_ABSENT);
    uint32_t brNotAbs = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brNotAbs, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brAbsZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brAbsZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr8(db, 16, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 16, CH_CELL_OBJECT);
    uint32_t brAbsK = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brAbsK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 16, 15);
    uint32_t brAbsS = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brAbsS, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 9, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brAbsP = e_cbnz32_raw(db, 16, 0);
    jc_add_fixup(jc, dStr, brAbsP, FIX_BC19, TGT_COLD, coldIdx);
    e_store_reg(db, R_UNDEF, dst);
    uint32_t brDoneAbs = e_b_raw(db, 0);

    uint32_t dynHitToUnpack = 0;
    if (splitDyn) {
        uint32_t coldHitJoin = db->len;
        patch_b26_local(db, brMegaHitOwn, coldHitJoin);
        patch_b26_local(db, brMegaHitOvf, coldHitJoin);
        patch_b26_local(db, brMegaHitPI, coldHitJoin);
        patch_b26_local(db, brMegaHitPD, coldHitJoin);
        patch_b26_local(db, brMegaHitPO, coldHitJoin);
        patch_b26_local(db, brHitOwn, coldHitJoin);
        patch_b26_local(db, brHitOvf, coldHitJoin);
        patch_b26_local(db, brHitPI, coldHitJoin);
        patch_b26_local(db, brHitPD, coldHitJoin);
        patch_b26_local(db, brHitPO, coldHitJoin);
        dynHitToUnpack = e_b_raw(db, 0);
    }

    /* Unpack SV and store (hot in mainB) */
    uint32_t unpackBlk = b->len;
    if (hasClOwn && !hasClProto) jc_add_fixup(jc, 1, clOwnToUnpack, FIX_B26, TGT_MAIN, unpackBlk);
    for (uint32_t k = 0; k < bakedHitCnt; k++) patch_b26_local(b, bakedHits[k], unpackBlk);
    if (splitDyn) {
        jc_add_fixup(jc, 1, dynHitToUnpack, FIX_B26, TGT_MAIN, unpackBlk);
    } else {
        patch_b26_local(b, brMegaHitOwn, unpackBlk);
        patch_b26_local(b, brMegaHitOvf, unpackBlk);
        patch_b26_local(b, brMegaHitPI, unpackBlk);
        patch_b26_local(b, brMegaHitPD, unpackBlk);
        patch_b26_local(b, brMegaHitPO, unpackBlk);
        patch_b26_local(b, brHitOwn, unpackBlk);
        patch_b26_local(b, brHitOvf, unpackBlk);
        patch_b26_local(b, brHitPI, unpackBlk);
        patch_b26_local(b, brHitPD, unpackBlk);
        patch_b26_local(b, brHitPO, unpackBlk);
    }
    e_unpack_sv_inline(jc, b);
    e_store_reg(b, 0, dst);

    if (splitDyn) jc_add_fixup(jc, 1, brDoneAbs, FIX_B26, TGT_MAIN, b->len);
    else patch_b26_local(b, brDoneAbs, b->len);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
    if (hasClProto) jc_add_fixup(jc, 1, clProtoBack, FIX_B26, TGT_MAIN, b->len);
}

static void jit_emit_set_prop_pic(
    JitCtx *jc, JitBuf *b, uint32_t objReg, uint32_t valReg,
    uint32_t rawAtom, uint32_t icIdx, int useBbObj, int populateBbObj,
    const ChFuncMeta *fm, const ChVmState *vm
) {
    (void)vm;
    uint32_t coldIdx = jc->coldB.len;
    e_mov64(&jc->coldB, 0, R_VM);
    e_mov64(&jc->coldB, 1, R_FP);
    e_load_reg(&jc->coldB, 2, objReg);
    e_imm32(&jc->coldB, 3, rawAtom);
    e_load_reg(&jc->coldB, 4, valReg);
    e_imm64(&jc->coldB, 5, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
    e_call_helper(&jc->coldB, (uint32_t)offsetof(ChJitHelpers, setProp));
    e_check_status_cold(jc, &jc->coldB, 1);
    uint32_t brBack = e_b_raw(&jc->coldB, 0);

    if (fm->ics == NULL || icIdx >= fm->numIcs) {
        uint32_t brCold = e_b_raw(b, 0);
        jc_add_fixup(jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
        jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
        return;
    }

    if (useBbObj) {
        JitBuf *cb = &jc->coldB;
        uint32_t bbReloadCold = cb->len;
        e_load_reg(cb, 0, objReg);
        e_lsr64(cb, 9, 0, 48);
        e_cmp32_val(cb, 9, 0xFFFEu, 10);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_mov32(cb, 9, 0);
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 10, R_CAGE, 9, 0);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 9, CH_CELL_OBJECT);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
        if (populateBbObj) {
            e_mov64(cb, 21, 10);
            e_mov32(cb, 24, 11);
        }
        uint32_t brReloadOk = e_b_raw(cb, 0);

        uint32_t brNeedReload = e_cbz64_raw(b, 21, 0);
        jc_add_fixup(jc, 0, brNeedReload, FIX_BC19, TGT_COLD, bbReloadCold);
        e_mov64(b, 10, 21);
        e_mov32(b, 11, 24);
        jc_add_fixup(jc, 1, brReloadOk, FIX_B26, TGT_MAIN, b->len);

        e_load_reg(b, 1, valReg);
        e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x60(b, 12); /* CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS */
        uint32_t brFroz = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brFroz, FIX_BC19, TGT_COLD, coldIdx);
        e_tst32_0x01(b, 12); /* CH_FLAG_PROTO_HOLDER */
        uint32_t brProtoH = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brProtoH, FIX_BC19, TGT_COLD, coldIdx);
    } else {
        e_load_reg(b, 0, objReg);
        e_load_reg(b, 1, valReg);
        e_lsr64(b, 9, 0, 48);
        e_cmp32_val(b, 9, 0xFFFEu, 10);
        uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
        e_mov32(b, 9, 0);
        uint32_t brNull = e_cbz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brNull, FIX_BC19, TGT_COLD, coldIdx);
        e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = objPtr */
        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
        uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
        e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x60(b, 12); /* CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS */
        uint32_t brFroz = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brFroz, FIX_BC19, TGT_COLD, coldIdx);
        e_tst32_0x01(b, 12); /* CH_FLAG_PROTO_HOLDER */
        uint32_t brProtoH = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brProtoH, FIX_BC19, TGT_COLD, coldIdx);

        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w11 = shapeId */
        if (populateBbObj) {
            e_mov64(b, 21, 10);
            e_mov32(b, 24, 11);
        }
    }

    /* Hybrid baked fast path: collect warmed OWN_INLINE and ADD_INLINE(_PROTO) entries first so
     * we can keep ONLY the warmed hot store in mainB and split dynamic entries[0..3] to coldB! */
    uint32_t bakedOwnShapes[4], bakedOwnSlots[4], bakedOwnCnt = 0;
    int hasBakedAdd = 0;
    uint32_t bAddShape = 0, bAddEp = 0, bAddSlot = 0, bAddNewSh = 0, bAddProto = 0, bAddKind = 0;
    {
        const ChPic4 *pic = &fm->ics[icIdx];
        for (uint32_t k = 0; k < 4u; k++) {
            const ChPicEntry e = pic->entries[k];
            if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
            if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                bakedOwnShapes[bakedOwnCnt] = e.shapeId;
                bakedOwnSlots[bakedOwnCnt] = e.slot;
                bakedOwnCnt++;
            }
        }
        const ChPicEntry e0 = pic->entries[0];
        uint32_t e0k = e0.kindEpoch & 0xFFu;
        uint32_t e0ep = e0.kindEpoch >> 8;
        if (vm != NULL && e0k != CH_PIC_EMPTY && e0.shapeId != CH_PIC_MEGA_SENTINEL &&
            e0ep == vm->picEpoch && (e0k == CH_PIC_ADD_INLINE || e0k == CH_PIC_ADD_INLINE_PROTO)) {
            uint32_t addSlot = (e0k == CH_PIC_ADD_INLINE_PROTO) ? (e0.slot & 0xFFu) : e0.slot;
            uint32_t newSh = (e0k == CH_PIC_ADD_INLINE_PROTO) ? (e0.slot >> 8) : e0.aux;
            if (addSlot < 256u && newSh != 0u) {
                hasBakedAdd = 1;
                bAddShape = e0.shapeId;
                bAddEp = e0ep;
                bAddSlot = addSlot;
                bAddNewSh = newSh;
                bAddProto = e0.aux;
                bAddKind = e0k;
            }
        }
    }

    int splitDyn = (bakedOwnCnt > 0u || hasBakedAdd) ? 1 : 0;
    JitBuf *db = splitDyn ? &jc->coldB : b;
    uint8_t dStr = splitDyn ? 1u : 0u;
    uint32_t brToDyn[12];
    uint8_t  brToDynKind[12];
    uint32_t brToDynCnt = 0;
    uint32_t bakedOwnBrs[4];
    uint32_t bakedOwnBrCnt = 0;
    uint32_t bakedAddBr = 0;

    if (bakedOwnCnt == 1u && !hasBakedAdd) {
        /* Monomorphic OWN_INLINE: falls straight through to ownStoreBlk with ZERO taken branches! */
        e_cmp32_val(b, 11, bakedOwnShapes[0], 9);
        brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0);
        brToDynKind[brToDynCnt++] = FIX_BC19;
        e_imm32(b, 15, bakedOwnSlots[0]);
    } else if (bakedOwnCnt > 0u) {
        for (uint32_t k = 0; k < bakedOwnCnt; k++) {
            e_cmp32_val(b, 11, bakedOwnShapes[k], 9);
            uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
            e_imm32(b, 15, bakedOwnSlots[k]);
            bakedOwnBrs[bakedOwnBrCnt++] = e_b_raw(b, 0);
            patch_b19_local(b, brMiss, b->len);
        }
        if (!hasBakedAdd) {
            brToDyn[brToDynCnt] = e_b_raw(b, 0);
            brToDynKind[brToDynCnt++] = FIX_B26;
        }
    }
    if (hasBakedAdd) {
        if (bakedOwnCnt == 0u) {
            /* Monomorphic ADD_INLINE(_PROTO): falls straight through to addStoreBlk with ZERO taken branches! */
            e_cmp32_val(b, 11, bAddShape, 9);
            brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            e_tst32_0x08(b, 12); /* CH_FLAG_OLD_GEN */
            brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            e_tst32_0x10(b, 12); /* CH_FLAG_NON_EXTENSIBLE */
            brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            e_tst32_0x01(b, 12); /* CH_FLAG_PROTO_HOLDER */
            brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
            e_cmp32_val(b, 9, bAddEp, 13);
            brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            if (bAddKind == CH_PIC_ADD_INLINE_PROTO) {
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
                e_cmp32_val(b, 9, bAddProto, 13);
                brToDyn[brToDynCnt] = e_bcond_raw(b, A64_NE, 0); brToDynKind[brToDynCnt++] = FIX_BC19;
            }
            e_imm32(b, 15, bAddSlot);
            e_imm32(b, 16, bAddNewSh);
        } else {
            uint32_t mBrs[8]; uint32_t mCnt = 0;
            e_cmp32_val(b, 11, bAddShape, 9);
            mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            e_tst32_0x08(b, 12);
            mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            e_tst32_0x10(b, 12);
            mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            e_tst32_0x01(b, 12);
            mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
            e_cmp32_val(b, 9, bAddEp, 13);
            mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            if (bAddKind == CH_PIC_ADD_INLINE_PROTO) {
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
                e_cmp32_val(b, 9, bAddProto, 13);
                mBrs[mCnt++] = e_bcond_raw(b, A64_NE, 0);
            }
            e_imm32(b, 15, bAddSlot);
            e_imm32(b, 16, bAddNewSh);
            bakedAddBr = e_b_raw(b, 0);
            for (uint32_t mi = 0; mi < mCnt; mi++) patch_b19_local(b, mBrs[mi], b->len);
            brToDyn[brToDynCnt] = e_b_raw(b, 0);
            brToDynKind[brToDynCnt++] = FIX_B26;
        }
    }

    /* Emit hot store blocks directly in mainB when warmed! */
    uint32_t ownStoreMainBlk = 0, addStoreMainBlk = 0;
    uint32_t brDoneInPlaceM = 0, brDoneOwnM = 0;
    if (bakedOwnCnt > 0u) {
        ownStoreMainBlk = b->len;
        for (uint32_t k = 0; k < bakedOwnBrCnt; k++) patch_b26_local(b, bakedOwnBrs[k], ownStoreMainBlk);
        e_cmp64(b, 1, R_TAGBASE);
        uint32_t brNotNumOwn = e_bcond_raw(b, A64_HS, 0);
        e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(b, 9, 9, 15);
        e_and32_7(b, 11, 9);
        e_cmp32_imm(b, 11, CH_STAG_BOXED_DOUBLE);
        uint32_t brNotOldBox = e_bcond_raw(b, A64_NE, 0);
        e_and32_not7(b, 9, 9);
        e_add64_uxtw(b, 9, R_CAGE, 9, 0);
        e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x40(b, 11);
        uint32_t brNotOwned = e_bcond_raw(b, A64_EQ, 0);
        e_str64(b, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        brDoneInPlaceM = e_b_raw(b, 0);
        uint32_t packOwnBlk = b->len;
        patch_b19_local(b, brNotNumOwn, packOwnBlk);
        patch_b19_local(b, brNotOldBox, packOwnBlk);
        patch_b19_local(b, brNotOwned, packOwnBlk);
        e_pack_sv_inline(jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
        e_emit_wb_guard(jc, b, 10, 12, coldIdx);
        e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChObjectCell));
        e_str32_idx(b, 2, 10, 15);
        if (hasBakedAdd) brDoneOwnM = e_b_raw(b, 0);
    }
    if (hasBakedAdd) {
        addStoreMainBlk = b->len;
        if (bakedOwnCnt > 0u) patch_b26_local(b, bakedAddBr, addStoreMainBlk);
        e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32(b, 9, 15);
        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_LS, 0), FIX_BC19, TGT_COLD, coldIdx);
        e_pack_sv_inline(jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 0xFFu);
        e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
        e_str32_idx(b, 2, 9, 15);
        e_str32(b, 16, 10, (uint32_t)offsetof(ChCellHeader, extra));
        if (populateBbObj) e_mov32(b, 24, 16);
    }

    /* Patch mainB -> dynSetCold AFTER hot store blocks (which may append cold tag packing to coldB!) */
    uint32_t dynSetCold = db->len;
    for (uint32_t i = 0; i < brToDynCnt; i++) {
        jc_add_fixup(jc, 0, brToDyn[i], brToDynKind[i], TGT_COLD, dynSetCold);
    }

    /* Dynamic scan of entries[0..3] (in coldB when warmed, in mainB when unwarmed!) */
    e_ldr32(db, 15, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
    e_imm64(db, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_add64_imm(db, 17, 14, 64);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 9, 11);
    uint32_t brFound0 = e_bcond_raw(db, A64_EQ, 0);
    uint32_t scanLoop = db->len;
    e_add64_imm(db, 14, 14, 16);
    e_cmp64(db, 14, 17);
    uint32_t brEnd = e_bcond_raw(db, A64_EQ, 0);
    jc_add_fixup(jc, dStr, brEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 9, 11);
    uint32_t brFoundN = e_bcond_raw(db, A64_EQ, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(db, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(db, (int32_t)scanLoop - (int32_t)db->len);

    uint32_t foundBlk = db->len;
    patch_b19_local(db, brFound0, foundBlk);
    patch_b19_local(db, brFoundN, foundBlk);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(db, 9, 13);
    /* CH_PIC_OWN_INLINE (1) does not depend on picEpoch */
    e_cmp32_imm(db, 9, CH_PIC_OWN_INLINE);
    uint32_t brNotOwnDyn = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    uint32_t brDoneInPlaceD = 0, brDoneOwnD = 0;
    if (bakedOwnCnt > 0u) {
        /* Jump directly to the shared mainB OWN_INLINE store block! */
        jc_add_fixup(jc, 1, e_b_raw(db, 0), FIX_B26, TGT_MAIN, ownStoreMainBlk);
    } else {
        e_cmp64(db, 1, R_TAGBASE);
        uint32_t brNotNumOwn = e_bcond_raw(db, A64_HS, 0);
        e_add64_imm(db, 9, 10, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(db, 9, 9, 15);
        e_and32_7(db, 11, 9);
        e_cmp32_imm(db, 11, CH_STAG_BOXED_DOUBLE);
        uint32_t brNotOldBox = e_bcond_raw(db, A64_NE, 0);
        e_and32_not7(db, 9, 9);
        e_add64_uxtw(db, 9, R_CAGE, 9, 0);
        e_ldr8(db, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x40(db, 11);
        uint32_t brNotOwned = e_bcond_raw(db, A64_EQ, 0);
        e_str64(db, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        brDoneInPlaceD = e_b_raw(db, 0);
        uint32_t packOwnBlk = db->len;
        patch_b19_local(db, brNotNumOwn, packOwnBlk);
        patch_b19_local(db, brNotOldBox, packOwnBlk);
        patch_b19_local(db, brNotOwned, packOwnBlk);
        e_pack_sv_inline(jc, db, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
        e_emit_wb_guard(jc, db, 10, 12, coldIdx);
        e_add64_imm(db, 10, 10, (uint32_t)sizeof(ChObjectCell));
        e_str32_idx(db, 2, 10, 15);
        brDoneOwnD = e_b_raw(db, 0);
    }

    patch_b19_local(db, brNotOwnDyn, db->len);
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 15);
    uint32_t brBadEp = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(db, 13, 13);

    /* CH_PIC_OWN_OVERFLOW (2) */
    e_cmp32_imm(db, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brNotOvf = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 16, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brNoOvf = e_cbz32_raw(db, 16, 0);
    jc_add_fixup(jc, dStr, brNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(db, 16, R_CAGE, 16, 0);
    e_ldr8(db, 12, 16, (uint32_t)offsetof(ChCellHeader, flags)); /* overflow cell flags */
    e_pack_sv_inline(jc, db, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
    e_emit_wb_guard(jc, db, 16, 12, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_add64_imm(db, 16, 16, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_str32_idx(db, 2, 16, 9);
    uint32_t brDoneOvf = e_b_raw(db, 0);

    /* CH_PIC_ADD_INLINE (4) & CH_PIC_ADD_INLINE_PROTO (19) */
    patch_b19_local(db, brNotOvf, db->len);
    e_tst32_0x08(db, 12); /* CH_FLAG_OLD_GEN */
    uint32_t brOld = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brOld, FIX_BC19, TGT_COLD, coldIdx);
    e_tst32_0x10(db, 12); /* CH_FLAG_NON_EXTENSIBLE */
    uint32_t brNonExt = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brNonExt, FIX_BC19, TGT_COLD, coldIdx);
    e_tst32_0x01(db, 12); /* CH_FLAG_PROTO_HOLDER */
    uint32_t brPH = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brPH, FIX_BC19, TGT_COLD, coldIdx);

    e_cmp32_imm(db, 13, CH_PIC_ADD_INLINE_PROTO);
    uint32_t brNotAddP = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_and32_ff(db, 15, 9);    /* w15 = addSlot */
    e_lsr32(db, 16, 9, 8);    /* w16 = newShape */
    uint32_t brDoAdd = e_b_raw(db, 0);

    patch_b19_local(db, brNotAddP, db->len);
    e_cmp32_imm(db, 13, CH_PIC_ADD_INLINE);
    uint32_t brNotAdd = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brNotAdd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));

    patch_b26_local(db, brDoAdd, db->len);
    uint32_t brDoneAddD = 0;
    if (hasBakedAdd) {
        jc_add_fixup(jc, 1, e_b_raw(db, 0), FIX_B26, TGT_MAIN, addStoreMainBlk);
    } else {
        e_ldr16(db, 9, 10, (uint32_t)offsetof(ChCellHeader, aux)); /* inlineCap */
        e_cmp32(db, 9, 15);
        uint32_t brCap = e_bcond_raw(db, A64_LS, 0);
        jc_add_fixup(jc, dStr, brCap, FIX_BC19, TGT_COLD, coldIdx);
        e_pack_sv_inline(jc, db, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 0xFFu);
        e_add64_imm(db, 9, 10, (uint32_t)sizeof(ChObjectCell));
        e_str32_idx(db, 2, 9, 15);
        e_str32(db, 16, 10, (uint32_t)offsetof(ChCellHeader, extra));
        if (populateBbObj) e_mov32(db, 24, 16);
        if (splitDyn) brDoneAddD = e_b_raw(db, 0);
    }

    uint32_t doneSp = b->len;
    if (bakedOwnCnt > 0u) {
        patch_b26_local(b, brDoneInPlaceM, doneSp);
        if (hasBakedAdd) patch_b26_local(b, brDoneOwnM, doneSp);
    }
    if (splitDyn) {
        if (bakedOwnCnt == 0u) {
            jc_add_fixup(jc, 1, brDoneInPlaceD, FIX_B26, TGT_MAIN, doneSp);
            jc_add_fixup(jc, 1, brDoneOwnD, FIX_B26, TGT_MAIN, doneSp);
        }
        jc_add_fixup(jc, 1, brDoneOvf, FIX_B26, TGT_MAIN, doneSp);
        if (!hasBakedAdd) jc_add_fixup(jc, 1, brDoneAddD, FIX_B26, TGT_MAIN, doneSp);
    } else {
        patch_b26_local(b, brDoneInPlaceD, doneSp);
        patch_b26_local(b, brDoneOwnD, doneSp);
        patch_b26_local(b, brDoneOvf, doneSp);
    }
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, doneSp);
}

/* -------------------------------------------------------------------------
 * Speculative Monomorphic & 2-Way Polymorphic Leaf Method Inliner
 * + Baked Direct JIT-to-JIT Call Fast Path
 *
 * Inspects warmed ChPic4 feedback at compile time. Guards strictly on immutable
 * shapeIds, prototype chain shapeIds, and calleeFnId (ZERO baked heap pointers,
 * 100% immune to minor/major GC relocation and prototype mutation!).
 * Inlined leaves execute strictly forward DAGs with ZERO allocations, ZERO GC
 * safepoints, and ZERO ChCallFrame push/pop; any guard miss bails cleanly to the
 * dynamic PIC + call path before mutating any state.
 * ------------------------------------------------------------------------- */

#define JIT_INL_MAX_WORDS 64u
#define JIT_INL_MAX_REGS  16u

typedef struct {
    uint32_t recvShapeId;
    uint8_t  picKind;     /* PROTO_INLINE / PROTO_DEEP_INLINE / PROTO_OVERFLOW / FN_OWN_INLINE / OWN_INLINE */
    uint8_t  hops;        /* 0..3 */
    uint16_t slotIdx;
    uint32_t protoShapes[4];
    uint32_t calleeFnId;
    uint8_t  isInlineLeaf;
    uint8_t  isDirectJit;
    uint8_t  isMutating;
    uint8_t  hasNested;
} JitMethodCand;

static inline void inl_load_off(JitBuf *b, uint32_t rt, uint32_t baseOff, uint32_t r) {
    e_ldr64(b, rt, R_SP, baseOff + r * 8u);
}
static inline void inl_store_off(JitBuf *b, uint32_t rt, uint32_t baseOff, uint32_t r) {
    e_str64(b, rt, R_SP, baseOff + r * 8u);
}

/* Compile-time read of a warmed global PIC slot (returns 1 and sets *outSv if valid). */
static int jit_peek_global_sv(const ChVmState *vm, const ChPic4 *ic, uint32_t *outSv) {
    if (!vm || !vm->cageBase || !ic) return 0;
    const ChPicEntry e = ic->entries[0];
    if (e.shapeId == 0u || (e.kindEpoch >> 8) != vm->picEpoch) return 0;
    uint32_t ek = e.kindEpoch & 0xFFu;
    uint32_t objOff = 0u;
    int isOvf = 0, checkTdz = 0;
    if (ek == CH_PIC_OWN_OVERFLOW)             { objOff = vm->globalObj; isOvf = 1; }
    else if (ek == CH_PIC_OWN_INLINE)          { objOff = vm->globalObj; isOvf = 0; }
    else if (ek == CH_PIC_GLOBAL_LEX_INLINE)   { objOff = vm->globalLexEnv; isOvf = 0; checkTdz = 1; }
    else if (ek == CH_PIC_GLOBAL_LEX_OVERFLOW) { objOff = vm->globalLexEnv; isOvf = 1; checkTdz = 1; }
    else return 0;
    if (objOff == 0u || (objOff & 7u) != 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell obj;
    memcpy(&obj, cage + objOff, sizeof(obj));
    if (obj.header.kind != CH_CELL_OBJECT || obj.header.extra != e.shapeId) return 0;
    uint32_t sv = 0;
    if (isOvf) {
        if (obj.overflow == 0u || (obj.overflow & 7u) != 0u) return 0;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + obj.overflow, sizeof(ovf));
        if (ovf.header.kind != CH_CELL_SV_ARRAY || e.slot >= ovf.len) return 0;
        memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e.slot * 4u, 4);
    } else {
        if (e.slot >= obj.header.aux) return 0;
        memcpy(&sv, cage + objOff + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
    }
    if (checkTdz && sv == CH_SV_EMPTY) return 0;
    *outSv = sv;
    return 1;
}

/* Check if a 1-arg CALL_METHOD inside a candidate leaf resolves to Math.sqrt/abs/floor/ceil/trunc. */
static uint32_t jit_peek_math_fast_id(const ChVmState *vm, const ChFuncMeta *cfm, uint32_t icIdx, int32_t recvGlobIc) {
    if (!vm || !vm->cageBase || !cfm || !cfm->ics || icIdx >= cfm->numIcs) return 0u;
    if (recvGlobIc < 0 || (uint32_t)recvGlobIc >= cfm->numIcs) return 0u;
    uint32_t recvSv = 0;
    if (!jit_peek_global_sv(vm, &cfm->ics[(uint32_t)recvGlobIc], &recvSv)) return 0u;
    if ((recvSv & CH_STAG_MASK) != CH_STAG_OBJECT || recvSv == 0u) return 0u;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell obj;
    memcpy(&obj, cage + recvSv, sizeof(obj));
    if (obj.header.kind != CH_CELL_OBJECT) return 0u;
    const ChPicEntry e = cfm->ics[icIdx].entries[0];
    if (e.shapeId != obj.header.extra || (e.kindEpoch >> 8) != vm->picEpoch) return 0u;
    uint32_t ek = e.kindEpoch & 0xFFu;
    uint32_t fnSv = 0;
    if (ek == CH_PIC_OWN_INLINE) {
        if (e.slot >= obj.header.aux) return 0u;
        memcpy(&fnSv, cage + recvSv + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
    } else if (ek == CH_PIC_OWN_OVERFLOW) {
        if (obj.overflow == 0u) return 0u;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + obj.overflow, sizeof(ovf));
        if (ovf.header.kind != CH_CELL_SV_ARRAY || e.slot >= ovf.len) return 0u;
        memcpy(&fnSv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e.slot * 4u, 4);
    } else {
        return 0u;
    }
    if ((fnSv & CH_STAG_MASK) != CH_STAG_OBJECT || fnSv == 0u) return 0u;
    ChCellHeader nh;
    memcpy(&nh, cage + fnSv, sizeof(nh));
    if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u) return 0u;
    if (nh.aux == CH_NATIVE_FAST_MATH_SQRT || nh.aux == CH_NATIVE_FAST_MATH_ABS ||
        nh.aux == CH_NATIVE_FAST_MATH_FLOOR || nh.aux == CH_NATIVE_FAST_MATH_CEIL ||
        nh.aux == CH_NATIVE_FAST_MATH_TRUNC) {
        return (uint32_t)nh.aux;
    }
    return 0u;
}

/* Check if a CALL_METHOD IC resolves to Array.prototype.push / pop via CH_PIC_ARRAY_PROTO_INLINE. */
static int jit_peek_array_proto_fast(
    const ChVmState *vm, const ChFuncMeta *cfm, uint32_t icIdx, uint32_t wantFastId,
    uint32_t *outProtoShape, uint32_t *outSlot
) {
    if (!vm || !vm->cageBase || !cfm || !cfm->ics || icIdx >= cfm->numIcs) return 0;
    const ChPicEntry e = cfm->ics[icIdx].entries[0];
    if ((e.kindEpoch >> 8) != vm->picEpoch || (e.kindEpoch & 0xFFu) != CH_PIC_ARRAY_PROTO_INLINE) return 0;
    if (e.shapeId == 0u || e.aux == 0u || e.aux != vm->arrayProto || e.slot >= 256u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell ap;
    memcpy(&ap, cage + e.aux, sizeof(ap));
    if (ap.header.kind != CH_CELL_OBJECT || ap.header.extra != e.shapeId || e.slot >= ap.header.aux) return 0;
    uint32_t fnSv = 0;
    memcpy(&fnSv, cage + e.aux + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
    if ((fnSv & CH_STAG_MASK) != CH_STAG_OBJECT || fnSv == 0u) return 0;
    ChCellHeader nh;
    memcpy(&nh, cage + fnSv, sizeof(nh));
    if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u || nh.aux != wantFastId) return 0;
    *outProtoShape = e.shapeId;
    *outSlot = e.slot;
    return 1;
}

static int jit_peek_prop_sv(const ChVmState *vm, uint32_t objSv, const ChPic4 *pic, uint32_t *outSv) {
    if (!vm || !vm->cageBase || !pic || !outSv) return 0;
    const uint8_t *cage = vm->cageBase;
    uint32_t tag = objSv & CH_STAG_MASK;
    uint32_t off = objSv & ~7u;
    if (off == 0u) return 0;
    if (tag == CH_STAG_CLOSURE) {
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        if (cl.header.kind != CH_CELL_CLOSURE) return 0;
        for (uint32_t k = 0; k < 4u; k++) {
            const ChPicEntry e = pic->entries[k];
            if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
            if ((e.kindEpoch >> 8) != vm->picEpoch) continue;
            uint32_t ek = e.kindEpoch & 0xFFu;
            if (ek == CH_PIC_CLOSURE_PROTOTYPE && (cl.header.flags & CH_FLAG_NON_CTOR) == 0u && cl.env != 0u) {
                *outSv = cl.env; /* CH_STAG_OBJECT == 0 */
                return 1;
            }
            if (ek == CH_PIC_FN_OWN_INLINE && cl.pad != 0u && e.slot < 256u) {
                ChObjectCell ho;
                memcpy(&ho, cage + cl.pad, sizeof(ho));
                if (ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e.shapeId) continue;
                uint32_t sv = CH_SV_EMPTY;
                if (e.slot < ho.header.aux) {
                    memcpy(&sv, cage + cl.pad + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
                } else if (ho.overflow != 0u && (ho.overflow & 7u) == 0u) {
                    uint32_t oi = e.slot - (uint32_t)ho.header.aux;
                    ChSmallValueArrayCell ovf;
                    memcpy(&ovf, cage + ho.overflow, sizeof(ovf));
                    if (ovf.header.kind == CH_CELL_SV_ARRAY && oi < ovf.len) {
                        memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
                    }
                }
                if (sv != CH_SV_EMPTY) { *outSv = sv; return 1; }
            }
        }
        return 0;
    }
    if (tag == CH_STAG_OBJECT) {
        ChObjectCell obj;
        memcpy(&obj, cage + off, sizeof(obj));
        if (obj.header.kind != CH_CELL_OBJECT) return 0;
        for (uint32_t k = 0; k < 4u; k++) {
            const ChPicEntry e = pic->entries[k];
            if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
            if ((e.kindEpoch >> 8) != vm->picEpoch || e.shapeId != obj.header.extra) continue;
            uint32_t ek = e.kindEpoch & 0xFFu;
            uint32_t sv = CH_SV_EMPTY;
            if (ek == CH_PIC_OWN_INLINE && e.slot < obj.header.aux) {
                memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
            } else if (ek == CH_PIC_OWN_OVERFLOW && obj.overflow != 0u && (obj.overflow & 7u) == 0u) {
                ChSmallValueArrayCell ovf;
                memcpy(&ovf, cage + obj.overflow, sizeof(ovf));
                if (ovf.header.kind == CH_CELL_SV_ARRAY && e.slot < ovf.len) {
                    memcpy(&sv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e.slot * 4u, 4);
                }
            }
            if (sv != CH_SV_EMPTY) { *outSv = sv; return 1; }
        }
    }
    return 0;
}

typedef struct {
    uint32_t wrapperFnId;
    uint32_t initFnId;
    uint16_t ctorCap;
    uint8_t  isWrapper;
    uint8_t  returnThisOnly;
    uint8_t  hasNested;
    uint8_t  initIsOverflow;
    uint16_t initSlot;
    uint32_t protoShape;
    uint32_t fnProtoShape;
    uint16_t applySlot;
    uint32_t bakedEpoch;
} JitCtorCand;

static uint32_t jit_resolve_method_cands(
    ChVmState *vm, const ChFuncMeta *callerFm, uint32_t rootCallerFnId, uint32_t callerFnId,
    uint32_t icIdx, int32_t recvGlobalIc, int hasPeekRecv, uint32_t peekRecvSv, uint32_t argc,
    JitMethodCand outCands[4], int allowEagerCompile, uint32_t inlDepth
);

static uint32_t jit_emit_cand_guard_and_jump(
    JitBuf *b, const JitMethodCand *c, int checkRecvShape
);

static int jit_resolve_ctor_cand(
    ChVmState *vm, const ChFuncMeta *callerFm, uint32_t rootCallerFnId, uint32_t peekSv,
    uint32_t inlDepth, JitCtorCand *out
);

/* Return 1 iff every CH_OP_RET in a forward-only canon body returns a proven primitive
 * (so `new Ctor(...)` is guaranteed to return the freshly allocated nursery `this` object!). */
static int jit_ctor_returns_prim_only(const uint32_t *canon, uint32_t codeLen) {
    uint8_t isTgt[JIT_INL_MAX_WORDS + 1u];
    memset(isTgt, 0, sizeof(isTgt));
    for (uint32_t p = 0; p < codeLen; ) {
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            uint32_t tgt = p + 1u + (uint32_t)(int32_t)(int16_t)(w >> 16);
            if (tgt < codeLen) isTgt[tgt] = 1u;
        }
        p += jit_insn_words(w);
    }
    uint32_t primMask = 0u;
    for (uint32_t p = 0; p < codeLen; ) {
        if (isTgt[p]) primMask = 0u;
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        if (op == CH_OP_RET) {
            if (a >= JIT_INL_MAX_REGS || (primMask & (1u << a)) == 0u) return 0;
        } else if (op == CH_OP_LOAD_IMM || op == CH_OP_LOAD_INT || op == CH_OP_LOAD_CONST ||
                   op == CH_OP_SUB || op == CH_OP_MUL || op == CH_OP_DIV ||
                   op == CH_OP_NEG || op == CH_OP_NOT || op == CH_OP_BIT_NOT ||
                   op == CH_OP_INC_REG || op == CH_OP_DEC_REG ||
                   op == CH_OP_BIT_AND || op == CH_OP_BIT_OR || op == CH_OP_BIT_XOR ||
                   op == CH_OP_SHL || op == CH_OP_SHR || op == CH_OP_USHR ||
                   (op >= CH_OP_LT && op <= CH_OP_STRICT_NEQ) ||
                   op == CH_OP_INSTANCEOF || op == CH_OP_GET_LENGTH) {
            if (a < JIT_INL_MAX_REGS) primMask |= (1u << a);
        } else if (op == CH_OP_MOVE && a < JIT_INL_MAX_REGS) {
            if (rb < JIT_INL_MAX_REGS && (primMask & (1u << rb)) != 0u) primMask |= (1u << a);
            else primMask &= ~(1u << a);
        } else if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                   op != CH_OP_SET_PROP && op != CH_OP_THROW && a < JIT_INL_MAX_REGS) {
            primMask &= ~(1u << a);
        }
        p += jit_insn_words(w);
    }
    return 1;
}

/* Exact forward must-alias dataflow for a freshly constructed nursery object produced at ctorPc -> ctorDstReg. */
static void jit_propagate_fresh_ctor(
    const uint32_t *canon, uint32_t codeLen, uint32_t ctorPc, uint32_t ctorDstReg,
    uint32_t outFreshAt[JIT_INL_MAX_WORDS]
) {
    uint8_t reached[JIT_INL_MAX_WORDS];
    memset(reached, 0, sizeof(reached));
    memset(outFreshAt, 0, sizeof(uint32_t) * JIT_INL_MAX_WORDS);
    if (codeLen == 0u || ctorDstReg >= JIT_INL_MAX_REGS) return;
    reached[0] = 1u;
    for (uint32_t p = 0; p < codeLen; ) {
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        uint32_t nextPc = p + jit_insn_words(w);
        if (reached[p]) {
            uint32_t mask = outFreshAt[p];
            uint32_t a = (w >> 8) & 0xFFu;
            uint32_t rb = (w >> 16) & 0xFFu;
            if (p == ctorPc) {
                mask = (1u << ctorDstReg);
            } else if (op == CH_OP_MOVE && a < JIT_INL_MAX_REGS) {
                if (rb < JIT_INL_MAX_REGS && (mask & (1u << rb)) != 0u) mask |= (1u << a);
                else mask &= ~(1u << a);
            } else if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                       op != CH_OP_SET_PROP && op != CH_OP_RET && op != CH_OP_THROW && a < JIT_INL_MAX_REGS) {
                mask &= ~(1u << a);
            }
            if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
                uint32_t tgt = p + 1u + (uint32_t)(int32_t)(int16_t)(w >> 16);
                if (tgt < codeLen) {
                    if (!reached[tgt]) { reached[tgt] = 1u; outFreshAt[tgt] = mask; }
                    else outFreshAt[tgt] &= mask;
                }
            }
            if (op != CH_OP_JMP && op != CH_OP_RET && op != CH_OP_THROW && nextPc < codeLen) {
                if (!reached[nextPc]) { reached[nextPc] = 1u; outFreshAt[nextPc] = mask; }
                else outFreshAt[nextPc] &= mask;
            }
        }
        p = nextPc;
    }
}

static int jit_can_inline_leaf(
    ChVmState *vm, const ChFuncMeta *callerFm, uint32_t rootCallerFnId, uint32_t callerFnId,
    uint32_t calleeFnId, int allowLoadThis, uint32_t inlDepth,
    int isCtor, uint32_t ctorCap,
    uint32_t cCanonOut[JIT_INL_MAX_WORDS], uint8_t *outHasMut, uint8_t *outHasNested
) {
    if (outHasMut) *outHasMut = 0;
    if (outHasNested) *outHasNested = 0;
    if (!vm || !callerFm || calleeFnId == callerFnId || calleeFnId == rootCallerFnId || calleeFnId >= vm->numFuncs) return 0;
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    if (cfm->code == NULL || cfm->codeLen == 0u || cfm->codeLen > JIT_INL_MAX_WORDS) return 0;
    if (cfm->code == chamois_interp_prep_stub_ptr() || cfm->code == chamois_interp_empty_code_ptr()) return 0;
    if ((cfm->pad0 & CH_FUNC_FLAG_COLD) != 0u) return 0;
    if (!isCtor && (cfm->closureFlags & CH_FLAG_CLASS_CTOR) != 0u) return 0;
    if ((cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) != (callerFm->pad1 & CH_FUNC_PAD1_REALM_MASK)) return 0;
    if (cfm->numRegs > JIT_INL_MAX_REGS) return 0;
    if (cfm->numIcs > 0u && cfm->ics == NULL) return 0;

    chamois_interp_unfuse_copy(cfm->code, cCanonOut, cfm->codeLen);

    int32_t cRegGlob[JIT_INL_MAX_REGS];
    uint8_t cPeekValid[JIT_INL_MAX_REGS];
    uint32_t cPeekSv[JIT_INL_MAX_REGS];
    for (uint32_t r = 0; r < JIT_INL_MAX_REGS; r++) { cRegGlob[r] = -1; cPeekValid[r] = 0u; cPeekSv[r] = 0u; }
    uint8_t isTgt[JIT_INL_MAX_WORDS + 1u];
    uint32_t insnPcs[JIT_INL_MAX_WORDS];
    uint32_t insnCnt = 0;
    memset(isTgt, 0, sizeof(isTgt));

    /* Pass 1: validate forward-only CFG & collect instruction starts */
    for (uint32_t p = 0; p < cfm->codeLen; ) {
        insnPcs[insnCnt++] = p;
        uint32_t w = cCanonOut[p];
        uint32_t op = w & 0xFFu;
        if (op >= CH_OP_COUNT) return 0;
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            if (sbx < 0) return 0; /* no loops */
            uint32_t tgt = p + 1u + (uint32_t)sbx;
            if (tgt >= cfm->codeLen) return 0;
            isTgt[tgt] = 1u;
        }
        p += jit_insn_words(w);
    }

    /* Pass 1.25 (isCtor only): exact forward must-alias dataflow for `this` so SET_PROP only touches fresh nursery `this`! */
    uint32_t thisMaskAt[JIT_INL_MAX_WORDS];
    if (isCtor) {
        uint8_t reached[JIT_INL_MAX_WORDS];
        memset(reached, 0, sizeof(reached));
        memset(thisMaskAt, 0, sizeof(thisMaskAt));
        reached[0] = 1u;
        for (uint32_t idx = 0; idx < insnCnt; idx++) {
            uint32_t p = insnPcs[idx];
            if (!reached[p]) continue;
            uint32_t mask = thisMaskAt[p];
            uint32_t w = cCanonOut[p];
            uint32_t op = w & 0xFFu;
            uint32_t a = (w >> 8) & 0xFFu;
            uint32_t rb = (w >> 16) & 0xFFu;
            uint32_t nextPc = p + jit_insn_words(w);
            if (op == CH_OP_LOAD_THIS && rb <= 1u && a < JIT_INL_MAX_REGS) {
                mask |= (1u << a);
            } else if (op == CH_OP_MOVE && a < JIT_INL_MAX_REGS) {
                if (rb < JIT_INL_MAX_REGS && (mask & (1u << rb)) != 0u) mask |= (1u << a);
                else mask &= ~(1u << a);
            } else if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                       op != CH_OP_SET_PROP && op != CH_OP_RET && op != CH_OP_THROW && a < JIT_INL_MAX_REGS) {
                mask &= ~(1u << a);
            }
            if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
                uint32_t tgt = p + 1u + (uint32_t)(int32_t)(int16_t)(w >> 16);
                if (!reached[tgt]) { reached[tgt] = 1u; thisMaskAt[tgt] = mask; }
                else thisMaskAt[tgt] &= mask;
            }
            if (op != CH_OP_JMP && op != CH_OP_RET && op != CH_OP_THROW && nextPc < cfm->codeLen) {
                if (!reached[nextPc]) { reached[nextPc] = 1u; thisMaskAt[nextPc] = mask; }
                else thisMaskAt[nextPc] &= mask;
            }
        }
    }

    /* Pass 1.5: backward reachability for guaranteed no-bail tail AND must-throw cold guards */
    uint8_t canTailNoBail[JIT_INL_MAX_WORDS + 1u];
    uint8_t mustThrow[JIT_INL_MAX_WORDS + 1u];
    memset(canTailNoBail, 0, sizeof(canTailNoBail));
    memset(mustThrow, 0, sizeof(mustThrow));
    for (int32_t idx = (int32_t)insnCnt - 1; idx >= 0; idx--) {
        uint32_t p = insnPcs[idx];
        uint32_t w = cCanonOut[p];
        uint32_t op = w & 0xFFu;
        uint32_t nxt = p + jit_insn_words(w);
        if (op == CH_OP_RET) {
            canTailNoBail[p] = 1u;
            mustThrow[p] = 0u;
        } else if (op == CH_OP_THROW) {
            mustThrow[p] = 1u;
        } else if (op == CH_OP_JMP) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            uint32_t tgt = p + 1u + (uint32_t)sbx;
            canTailNoBail[p] = canTailNoBail[tgt];
            mustThrow[p] = mustThrow[tgt];
        } else if (op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            uint32_t tgt = p + 1u + (uint32_t)sbx;
            mustThrow[p] = (mustThrow[tgt] && nxt < cfm->codeLen && mustThrow[nxt]) ? 1u : 0u;
        } else {
            if (op == CH_OP_NOP || op == CH_OP_LOAD_IMM || op == CH_OP_LOAD_INT || op == CH_OP_MOVE) {
                canTailNoBail[p] = (nxt < cfm->codeLen) ? canTailNoBail[nxt] : 0u;
            }
            mustThrow[p] = (nxt < cfm->codeLen) ? mustThrow[nxt] : 0u;
        }
    }
    if (mustThrow[0]) return 0; /* never inline functions that unconditionally throw */

    /* Pass 2: validate allowlisted zero-GC ops, terminal mutations, nursery ctors, and 1-level nested leaves */
    uint8_t hasExtMut = 0u, hasCtor = 0u, hasNested = 0u;
    uint32_t nestedCallCount = 0u, ctorCount = 0u, leafCtorCap = 0u;
    uint32_t freshAt[JIT_INL_MAX_WORDS];
    memset(freshAt, 0, sizeof(freshAt));
    for (uint32_t p = 0; p < cfm->codeLen; ) {
        if (isTgt[p]) {
            for (uint32_t r = 0; r < JIT_INL_MAX_REGS; r++) { cRegGlob[r] = -1; cPeekValid[r] = 0u; }
        }
        uint32_t w = cCanonOut[p];
        uint32_t op = w & 0xFFu;
        if (mustThrow[p]) {
            /* Cold guard block guaranteed to throw: emits a single `b bailColdIdx` with zero side effects! */
            p += jit_insn_words(w);
            continue;
        }
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        uint32_t rc = (w >> 24) & 0xFFu;
        switch (op) {
            case CH_OP_NOP:
            case CH_OP_JMP:
            case CH_OP_JMP_FALSE:
            case CH_OP_JMP_TRUE:
            case CH_OP_RET:
            case CH_OP_THROW:
                break;
            case CH_OP_LOAD_INT:
            case CH_OP_LOAD_IMM:
            case CH_OP_GET_UPVAL:
            case CH_OP_LOAD_CELL:
            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV:
            case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
            case CH_OP_INC_REG: case CH_OP_DEC_REG:
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
            case CH_OP_INSTANCEOF:
            case CH_OP_GET_ELEM:
            case CH_OP_GET_LENGTH:
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            case CH_OP_NEW_ARRAY:
                if (!isCtor || rb != 0u || (rc != CH_ELEM_PACKED_SV && rc != CH_ELEM_PACKED_DOUBLE)) return 0;
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            case CH_OP_LOAD_CONST:
                if (cfm->consts == NULL) return 0;
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            case CH_OP_MOVE:
                if (a < JIT_INL_MAX_REGS && rb < JIT_INL_MAX_REGS) {
                    cRegGlob[a] = cRegGlob[rb];
                    cPeekValid[a] = cPeekValid[rb];
                    cPeekSv[a] = cPeekSv[rb];
                }
                break;
            case CH_OP_LOAD_THIS:
                if (!allowLoadThis || rb > 1u) return 0;
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            case CH_OP_GET_PROP: {
                if (p + 1u >= cfm->codeLen) return 0;
                uint32_t ic = cCanonOut[p + 1u] >> 16;
                if (cfm->ics == NULL || ic >= cfm->numIcs) return 0;
                int hasOwn = 0;
                for (uint32_t k = 0; k < 4u; k++) {
                    const ChPicEntry e = cfm->ics[ic].entries[k];
                    if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                    uint32_t ek = e.kindEpoch & 0xFFu;
                    if ((ek == CH_PIC_OWN_INLINE || ek == CH_PIC_OWN_OVERFLOW) && e.slot < 256u) {
                        hasOwn = 1; break;
                    }
                }
                if (!hasOwn) return 0;
                uint8_t prevV = (rb < JIT_INL_MAX_REGS) ? cPeekValid[rb] : 0u;
                uint32_t prevSv = (rb < JIT_INL_MAX_REGS) ? cPeekSv[rb] : 0u;
                if (a < JIT_INL_MAX_REGS) {
                    cRegGlob[a] = -1;
                    uint32_t psv = 0;
                    if (prevV && jit_peek_prop_sv(vm, prevSv, &cfm->ics[ic], &psv)) {
                        cPeekValid[a] = 1u; cPeekSv[a] = psv;
                    } else {
                        cPeekValid[a] = 0u;
                    }
                }
                break;
            }
            case CH_OP_SET_PROP: {
                if (p + 2u >= cfm->codeLen) return 0;
                uint32_t ic = cCanonOut[p + 1u] >> 16;
                if (cfm->ics == NULL || ic >= cfm->numIcs) return 0;
                int isFreshTarget = isCtor
                    ? (a < JIT_INL_MAX_REGS && (thisMaskAt[p] & (1u << a)) != 0u)
                    : (leafCtorCap > 0u && a < JIT_INL_MAX_REGS && (freshAt[p] & (1u << a)) != 0u);
                if (isCtor || isFreshTarget) {
                    /* Fresh nursery object (`this` in ctor, or `result = new Ctor(...)` in factory leaf):
                     * rolled back atomically via vm->nurseryPtr restore on any bailout! */
                    if (!isFreshTarget) return 0;
                    uint32_t effCap = isCtor ? ctorCap : leafCtorCap;
                    int hasOk = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = cfm->ics[ic].entries[k];
                        uint32_t ek = e.kindEpoch & 0xFFu;
                        if (ek == CH_PIC_EMPTY || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        uint32_t ep = e.kindEpoch >> 8;
                        if (ek == CH_PIC_ADD_INLINE && ep == vm->picEpoch && e.slot < effCap && e.aux != 0u) {
                            hasOk = 1; break;
                        }
                        if (ek == CH_PIC_ADD_INLINE_PROTO && ep == vm->picEpoch &&
                            (e.slot & 0xFFu) < effCap && (e.slot >> 8) != 0u) {
                            hasOk = 1; break;
                        }
                        if (ek == CH_PIC_OWN_INLINE && e.slot < effCap) {
                            hasOk = 1; break;
                        }
                    }
                    if (!hasOk) return 0;
                } else {
                    if (hasCtor || !canTailNoBail[p + 2u]) return 0;
                    int hasOwn = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = cfm->ics[ic].entries[k];
                        if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                            hasOwn = 1; break;
                        }
                    }
                    if (!hasOwn) return 0;
                    hasExtMut = 1u;
                }
                break;
            }
            case CH_OP_GET_GLOBAL: {
                if (p + 1u >= cfm->codeLen) return 0;
                uint32_t ic = cCanonOut[p + 1u] >> 16;
                if (cfm->ics == NULL || ic >= cfm->numIcs) return 0;
                const ChPicEntry e = cfm->ics[ic].entries[0];
                uint32_t ek = e.kindEpoch & 0xFFu;
                if (e.shapeId == 0u || (e.kindEpoch >> 8) != vm->picEpoch) return 0;
                if (ek != CH_PIC_OWN_INLINE && ek != CH_PIC_OWN_OVERFLOW &&
                    ek != CH_PIC_GLOBAL_LEX_INLINE && ek != CH_PIC_GLOBAL_LEX_OVERFLOW) return 0;
                if (a < JIT_INL_MAX_REGS) {
                    cRegGlob[a] = (int32_t)ic;
                    uint32_t gsv = 0;
                    if (jit_peek_global_sv(vm, &cfm->ics[ic], &gsv)) {
                        cPeekValid[a] = 1u; cPeekSv[a] = gsv;
                    } else {
                        cPeekValid[a] = 0u;
                    }
                }
                break;
            }
            case CH_OP_CONSTRUCT: {
                /* Atomic watermark-rollback constructor inside depth-0 leaf or outer constructor! */
                if (inlDepth != 0u || hasExtMut || ctorCount >= 1u || nestedCallCount >= 2u) return 0;
                if (rb >= JIT_INL_MAX_REGS || rb + rc >= JIT_INL_MAX_REGS || !cPeekValid[rb]) return 0;
                JitCtorCand subCc;
                if (!jit_resolve_ctor_cand(vm, cfm, rootCallerFnId, cPeekSv[rb], 1u, &subCc)) return 0;
                if (subCc.hasNested != 0u) return 0;
                if (subCc.wrapperFnId == callerFnId || subCc.wrapperFnId == calleeFnId ||
                    subCc.initFnId == callerFnId || subCc.initFnId == calleeFnId) return 0;
                hasCtor = 1u;
                hasNested = 1u;
                ctorCount++;
                nestedCallCount++;
                if (!isCtor && subCc.returnThisOnly != 0u && a < JIT_INL_MAX_REGS) {
                    leafCtorCap = subCc.ctorCap;
                    jit_propagate_fresh_ctor(cCanonOut, cfm->codeLen, p, a, freshAt);
                }
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            }
            case CH_OP_CALL_METHOD: {
                if (p + 1u >= cfm->codeLen || rb >= JIT_INL_MAX_REGS) return 0;
                uint32_t ic = cCanonOut[p + 1u] >> 16;
                uint32_t dummySh = 0, dummySl = 0;
                if (rc == 1u && jit_peek_math_fast_id(vm, cfm, ic, cRegGlob[rb]) != 0u) {
                    /* 1-arg Math.* */
                } else if (!isCtor && !hasCtor && rc == 1u && p + 2u < cfm->codeLen && canTailNoBail[p + 2u] &&
                           jit_peek_array_proto_fast(vm, cfm, ic, CH_NATIVE_FAST_ARRAY_PUSH, &dummySh, &dummySl)) {
                    hasExtMut = 1u;
                } else if (!isCtor && !hasCtor && rc == 0u && p + 2u < cfm->codeLen && canTailNoBail[p + 2u] &&
                           jit_peek_array_proto_fast(vm, cfm, ic, CH_NATIVE_FAST_ARRAY_POP, &dummySh, &dummySl)) {
                    hasExtMut = 1u;
                } else if (inlDepth == 0u && nestedCallCount < 2u && rb + rc < JIT_INL_MAX_REGS) {
                    JitMethodCand subC[4];
                    uint32_t subN = jit_resolve_method_cands(vm, cfm, rootCallerFnId, calleeFnId, ic,
                                                             cRegGlob[rb], cPeekValid[rb], cPeekSv[rb], rc, subC, 0, 1u);
                    if (subN == 0u || !subC[0].isInlineLeaf) return 0;
                    uint32_t targetSubFn = subC[0].calleeFnId;
                    uint8_t subIsCl = (subC[0].picKind == CH_PIC_FN_OWN_INLINE) ? 1u : 0u;
                    int allMatch = 1;
                    for (uint32_t si = 1u; si < subN; si++) {
                        uint8_t sCl = (subC[si].picKind == CH_PIC_FN_OWN_INLINE) ? 1u : 0u;
                        if (!subC[si].isInlineLeaf || subC[si].calleeFnId != targetSubFn || sCl != subIsCl) {
                            allMatch = 0; break;
                        }
                    }
                    if (!allMatch) return 0;
                    if (subC[0].isMutating) {
                        if (isCtor || hasCtor || p + 2u >= cfm->codeLen || !canTailNoBail[p + 2u]) return 0;
                        hasExtMut = 1u;
                    }
                    hasNested = 1u;
                    nestedCallCount++;
                } else {
                    return 0;
                }
                if (a < JIT_INL_MAX_REGS) { cRegGlob[a] = -1; cPeekValid[a] = 0u; }
                break;
            }
            default:
                return 0;
        }
        p += jit_insn_words(w);
    }
    if (outHasMut) *outHasMut = (hasExtMut || hasCtor) ? 1u : 0u;
    if (outHasNested) *outHasNested = hasNested;
    return 1;
}

/* Detect forwarding constructor wrappers of the form `function() { [return] this.<init>.apply(this, arguments); }`
 * (e.g. Prototype.js `Class.create()`). Zero hardcoded names; checks exact bytecode + Function.prototype.apply PIC! */
static int jit_detect_apply_init_wrapper(
    const ChVmState *vm, const ChFuncMeta *wfm,
    uint32_t *outInitIc, uint8_t *outReturnsInit,
    uint32_t *outFnProtoShape, uint16_t *outApplySlot
) {
    if (!vm || !vm->cageBase || !wfm || !wfm->code || !wfm->ics) return 0;
    if (wfm->numParams != 0u || wfm->codeLen < 6u || wfm->codeLen > 24u || wfm->numRegs > 16u) return 0;
    if (wfm->code == chamois_interp_prep_stub_ptr() || wfm->code == chamois_interp_empty_code_ptr()) return 0;
    uint32_t wCanon[24];
    chamois_interp_unfuse_copy(wfm->code, wCanon, wfm->codeLen);
    /* Tag register roles: 0=none, 1=args, 2=this, 3=initFn, 4=callRet, 5=undef */
    uint8_t rTag[16];
    memset(rTag, 0, sizeof(rTag));
    int sawArgs = 0, sawGetProp = 0, sawCall = 0;
    uint32_t initIc = 0, applyIc = 0;
    uint8_t returnsInit = 0;
    for (uint32_t p = 0; p < wfm->codeLen; ) {
        uint32_t w = wCanon[p];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        uint32_t rc = (w >> 24) & 0xFFu;
        if (op == CH_OP_NOP) { p += 1u; continue; }
        if (op == CH_OP_LOAD_ARGUMENTS && (w >> 16) == 0xFFFFu && !sawArgs && a < 16u) {
            rTag[a] = 1u; sawArgs = 1;
        } else if (op == CH_OP_LOAD_THIS && rb <= 1u && a < 16u) {
            rTag[a] = 2u;
        } else if (op == CH_OP_MOVE && a < 16u && rb < 16u) {
            rTag[a] = rTag[rb];
        } else if (op == CH_OP_GET_PROP && !sawGetProp && p + 1u < wfm->codeLen && a < 16u && rb < 16u && rTag[rb] == 2u) {
            initIc = wCanon[p + 1u] >> 16;
            rTag[a] = 3u; sawGetProp = 1;
        } else if (op == CH_OP_CALL_METHOD && sawArgs && sawGetProp && !sawCall && p + 1u < wfm->codeLen &&
                   rc == 2u && a < 16u && rb + 2u < 16u &&
                   rTag[rb] == 3u && rTag[rb + 1u] == 2u && rTag[rb + 2u] == 1u) {
            applyIc = wCanon[p + 1u] >> 16;
            rTag[a] = 4u; sawCall = 1;
        } else if (op == CH_OP_LOAD_IMM && sawCall && rb == 0u && a < 16u) {
            rTag[a] = 5u;
        } else if (op == CH_OP_RET && sawCall && p + 1u == wfm->codeLen && a < 16u && (rTag[a] == 4u || rTag[a] == 5u)) {
            returnsInit = (rTag[a] == 4u) ? 1u : 0u;
            /* Verify applyIc points to Function.prototype.apply via CH_PIC_CLOSURE_PROTO_INLINE */
            if (initIc >= wfm->numIcs || applyIc >= wfm->numIcs) return 0;
            const ChPicEntry ae = wfm->ics[applyIc].entries[0];
            if ((ae.kindEpoch >> 8) != vm->picEpoch || (ae.kindEpoch & 0xFFu) != CH_PIC_CLOSURE_PROTO_INLINE) return 0;
            if (ae.aux == 0u || ae.aux != vm->functionProto || ae.shapeId == 0u || ae.slot >= 256u) return 0;
            const uint8_t *cage = vm->cageBase;
            ChObjectCell fp;
            memcpy(&fp, cage + ae.aux, sizeof(fp));
            if (fp.header.kind != CH_CELL_OBJECT || fp.header.extra != ae.shapeId || ae.slot >= fp.header.aux) return 0;
            uint32_t apSv = 0;
            memcpy(&apSv, cage + ae.aux + sizeof(ChObjectCell) + (size_t)ae.slot * 4u, 4);
            if ((apSv & CH_STAG_MASK) != CH_STAG_OBJECT || apSv == 0u) return 0;
            ChCellHeader nh;
            memcpy(&nh, cage + apSv, sizeof(nh));
            if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u || nh.aux != CH_NATIVE_FAST_FN_APPLY) return 0;
            *outInitIc = initIc;
            *outReturnsInit = returnsInit;
            *outFnProtoShape = ae.shapeId;
            *outApplySlot = (uint16_t)ae.slot;
            return 1;
        } else {
            return 0;
        }
        p += jit_insn_words(w);
    }
    return 0;
}

/* Resolve a compile-time peeked constructor closure into a direct or Class.create()-wrapper inline candidate. */
static int jit_resolve_ctor_cand(
    ChVmState *vm, const ChFuncMeta *callerFm, uint32_t rootCallerFnId, uint32_t peekSv,
    uint32_t inlDepth, JitCtorCand *out
) {
    if (!vm || !vm->cageBase || !callerFm || !out) return 0;
    if ((peekSv & CH_STAG_MASK) != CH_STAG_CLOSURE) return 0;
    uint32_t clOff = peekSv & ~7u;
    if (clOff == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChClosureCell cl;
    memcpy(&cl, cage + clOff, sizeof(cl));
    if (cl.header.kind != CH_CELL_CLOSURE || (cl.header.flags & CH_FLAG_NON_CTOR) != 0u) return 0;
    if (cl.env == 0u || (cl.header.extra & CH_UNMAT_FN_BIT) != 0u || cl.header.extra >= vm->numFuncs) return 0;
    uint32_t wFnId = cl.header.extra;
    const ChFuncMeta *wfm = &vm->funcs[wFnId];
    if (wFnId == rootCallerFnId || wfm->pad1 != (uint16_t)vm->padFast) return 0;
    if ((wfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0u) return 0;
    uint32_t cap = ch_ctor_inline_cap(wfm);
    if (cap > 16u) return 0;

    uint32_t cCanonTmp[JIT_INL_MAX_WORDS];
    uint8_t cMut = 0, cNest = 0;
    /* Case 1: Direct constructor */
    if (jit_can_inline_leaf(vm, callerFm, rootCallerFnId, rootCallerFnId, wFnId, 1, inlDepth, 1, cap, cCanonTmp, &cMut, &cNest)) {
        memset(out, 0, sizeof(*out));
        out->wrapperFnId = wFnId;
        out->initFnId = wFnId;
        out->ctorCap = (uint16_t)cap;
        out->isWrapper = 0u;
        out->returnThisOnly = (uint8_t)jit_ctor_returns_prim_only(cCanonTmp, wfm->codeLen);
        out->hasNested = cNest;
        out->bakedEpoch = vm->picEpoch;
        return 1;
    }

    /* Case 2: Forwarding wrapper (`function() { [return] this.<init>.apply(this, arguments); }`) */
    uint32_t initIc = 0, fnProtoShape = 0;
    uint8_t returnsInit = 0;
    uint16_t applySlot = 0;
    if (jit_detect_apply_init_wrapper(vm, wfm, &initIc, &returnsInit, &fnProtoShape, &applySlot)) {
        ChObjectCell protoObj;
        memcpy(&protoObj, cage + cl.env, sizeof(protoObj));
        /* The JIT code keeps this shape id, so it must not be a dictionary shape (see CH_SHAPE_IS_DICT). */
        if (protoObj.header.kind != CH_CELL_OBJECT || protoObj.header.extra == 0u || CH_SHAPE_IS_DICT(protoObj.header.extra)) return 0;
        int foundInit = 0;
        uint8_t isOvf = 0;
        uint32_t initSlot = 0;
        const ChPic4 *pic = &wfm->ics[initIc];
        if (pic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL &&
            (pic->entries[0].kindEpoch >> 8) == vm->picEpoch && vm->megaGetCache != NULL) {
            uint32_t gAtom = pic->entries[0].slot;
            uint32_t mIdx = (((0u ^ cl.env) * 2654435761u) ^ (gAtom * 2246822519u)) >> 21;
            const ChMegaGetEntry *me = &vm->megaGetCache[mIdx];
            uint32_t mek = me->kindEpoch & 0xFFu;
            if (me->shapeId == 0u && me->atomId == gAtom && me->aux == cl.env &&
                (me->kindEpoch >> 8) == vm->picEpoch && me->holderShape == protoObj.header.extra) {
                if (mek == CH_PIC_PROTO_INLINE && me->slot < protoObj.header.aux) {
                    foundInit = 1; isOvf = 0; initSlot = me->slot;
                } else if (mek == CH_PIC_PROTO_OVERFLOW && (me->slot >> 16) == 0u) {
                    foundInit = 1; isOvf = 1; initSlot = me->slot & 0xFFFFu;
                }
            }
        } else {
            for (uint32_t k = 0; k < 4u; k++) {
                const ChPicEntry e = pic->entries[k];
                uint32_t ek = e.kindEpoch & 0xFFu;
                if (ek == CH_PIC_EMPTY || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                if (e.shapeId != 0u || e.aux != cl.env || (e.kindEpoch >> 8) != vm->picEpoch) continue;
                if (ek == CH_PIC_PROTO_INLINE && e.slot < protoObj.header.aux) {
                    foundInit = 1; isOvf = 0; initSlot = e.slot; break;
                } else if (ek == CH_PIC_PROTO_OVERFLOW && (e.slot >> 16) == 0u) {
                    foundInit = 1; isOvf = 1; initSlot = e.slot & 0xFFFFu; break;
                }
            }
        }
        if (!foundInit || initSlot >= 256u) return 0;
        uint32_t initSv = CH_SV_EMPTY;
        if (isOvf) {
            if (protoObj.overflow == 0u || (protoObj.overflow & 7u) != 0u) return 0;
            ChSmallValueArrayCell ovf;
            memcpy(&ovf, cage + protoObj.overflow, sizeof(ovf));
            if (ovf.header.kind != CH_CELL_SV_ARRAY || initSlot >= ovf.len) return 0;
            memcpy(&initSv, cage + protoObj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)initSlot * 4u, 4);
        } else {
            memcpy(&initSv, cage + cl.env + sizeof(ChObjectCell) + (size_t)initSlot * 4u, 4);
        }
        if ((initSv & CH_STAG_MASK) != CH_STAG_CLOSURE) return 0;
        uint32_t initClOff = initSv & ~7u;
        if (initClOff == 0u) return 0;
        ChClosureCell initCl;
        memcpy(&initCl, cage + initClOff, sizeof(initCl));
        if (initCl.header.kind != CH_CELL_CLOSURE || initCl.pad != 0u ||
            (initCl.header.flags & CH_FLAG_CLASS_CTOR) != 0u ||
            (initCl.header.extra & CH_UNMAT_FN_BIT) != 0u || initCl.header.extra >= vm->numFuncs) return 0;
        uint32_t iFnId = initCl.header.extra;
        const ChFuncMeta *ifm = &vm->funcs[iFnId];
        if (iFnId == rootCallerFnId || iFnId == wFnId || ifm->pad1 != (uint16_t)vm->padFast) return 0;
        if ((ifm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) == 0u) return 0;
        if (jit_can_inline_leaf(vm, callerFm, rootCallerFnId, rootCallerFnId, iFnId, 1, inlDepth, 1, cap, cCanonTmp, &cMut, &cNest)) {
            memset(out, 0, sizeof(*out));
            out->wrapperFnId = wFnId;
            out->initFnId = iFnId;
            out->ctorCap = (uint16_t)cap;
            out->isWrapper = 1u;
            out->returnThisOnly = (!returnsInit || jit_ctor_returns_prim_only(cCanonTmp, ifm->codeLen)) ? 1u : 0u;
            out->hasNested = cNest;
            out->initIsOverflow = isOvf;
            out->initSlot = (uint16_t)initSlot;
            out->protoShape = protoObj.header.extra;
            out->fnProtoShape = fnProtoShape;
            out->applySlot = applySlot;
            out->bakedEpoch = vm->picEpoch;
            return 1;
        }
    }
    return 0;
}

/* Resolve warmed ChPic4 entries for a CALL_METHOD site into immutable shape+proto+fnId candidates. */
static uint32_t jit_resolve_method_cands(
    ChVmState *vm, const ChFuncMeta *callerFm, uint32_t rootCallerFnId, uint32_t callerFnId,
    uint32_t icIdx, int32_t recvGlobalIc, int hasPeekRecv, uint32_t peekRecvSv, uint32_t argc,
    JitMethodCand outCands[4], int allowEagerCompile, uint32_t inlDepth
) {
    if (!vm || !vm->cageBase || !callerFm || !callerFm->ics || icIdx >= callerFm->numIcs) return 0u;
    const ChPic4 *pic = &callerFm->ics[icIdx];
    if (pic->entries[0].shapeId == 0u || pic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL) return 0u;

    const uint8_t *cage = vm->cageBase;
    ChJitState *jst = (ChJitState *)vm->jitState;
    uint32_t cCanonTmp[JIT_INL_MAX_WORDS];
    uint32_t cnt = 0;

    for (uint32_t k = 0; k < 4u; k++) {
        const ChPicEntry e = pic->entries[k];
        if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
        if ((e.kindEpoch >> 8) != vm->picEpoch) continue;
        uint32_t ek = e.kindEpoch & 0xFFu;

        JitMethodCand cand;
        memset(&cand, 0, sizeof(cand));
        cand.recvShapeId = e.shapeId;
        cand.picKind = (uint8_t)ek;

        uint32_t slotSv = 0;
        if (ek == CH_PIC_PROTO_INLINE || ek == CH_PIC_PROTO_DEEP_INLINE || ek == CH_PIC_PROTO_OVERFLOW) {
            uint32_t pOff = e.aux;
            if (pOff == 0u || (pOff & 7u) != 0u) continue;
            uint32_t extraHops = (ek == CH_PIC_PROTO_INLINE) ? 0u : (e.slot >> 16);
            uint32_t sIdx = e.slot & 0xFFFFu;
            if (extraHops > 2u || sIdx >= 256u) continue;
            cand.hops = (uint8_t)(1u + extraHops);
            cand.slotIdx = (uint16_t)sIdx;
            int chainOk = 1;
            uint32_t curOff = pOff;
            for (uint32_t h = 0; h < cand.hops; h++) {
                if (curOff == 0u || (curOff & 7u) != 0u) { chainOk = 0; break; }
                ChObjectCell po;
                memcpy(&po, cage + curOff, sizeof(po));
                if (po.header.kind != CH_CELL_OBJECT || po.header.extra == 0u || CH_SHAPE_IS_DICT(po.header.extra)) { chainOk = 0; break; }
                cand.protoShapes[h] = po.header.extra;
                if (h + 1u < cand.hops) {
                    curOff = po.proto;
                } else {
                    if (ek == CH_PIC_PROTO_OVERFLOW) {
                        if (po.overflow == 0u || (po.overflow & 7u) != 0u) { chainOk = 0; break; }
                        ChSmallValueArrayCell ovf;
                        memcpy(&ovf, cage + po.overflow, sizeof(ovf));
                        if (ovf.header.kind != CH_CELL_SV_ARRAY || sIdx >= ovf.len) { chainOk = 0; break; }
                        memcpy(&slotSv, cage + po.overflow + sizeof(ChSmallValueArrayCell) + (size_t)sIdx * 4u, 4);
                    } else {
                        if (sIdx >= po.header.aux) { chainOk = 0; break; }
                        memcpy(&slotSv, cage + curOff + sizeof(ChObjectCell) + (size_t)sIdx * 4u, 4);
                    }
                }
            }
            if (!chainOk) continue;
        } else if ((ek == CH_PIC_FN_OWN_INLINE || ek == CH_PIC_OWN_INLINE || ek == CH_PIC_OWN_OVERFLOW) &&
                   e.slot < 256u &&
                   (hasPeekRecv || (recvGlobalIc >= 0 && (uint32_t)recvGlobalIc < callerFm->numIcs))) {
            uint32_t globSv = 0;
            if (hasPeekRecv) {
                globSv = peekRecvSv;
            } else if (!jit_peek_global_sv(vm, &callerFm->ics[(uint32_t)recvGlobalIc], &globSv)) {
                continue;
            }
            uint32_t holderOff = 0;
            if (ek == CH_PIC_FN_OWN_INLINE) {
                if ((globSv & CH_STAG_MASK) != CH_STAG_CLOSURE) continue;
                uint32_t clOff = globSv & ~7u;
                if (clOff == 0u) continue;
                ChClosureCell cl;
                memcpy(&cl, cage + clOff, sizeof(cl));
                if (cl.header.kind != CH_CELL_CLOSURE || cl.pad == 0u) continue;
                holderOff = cl.pad;
            } else {
                if ((globSv & CH_STAG_MASK) != CH_STAG_OBJECT || globSv == 0u) continue;
                holderOff = globSv;
            }
            ChObjectCell ho;
            memcpy(&ho, cage + holderOff, sizeof(ho));
            if (ho.header.kind != CH_CELL_OBJECT || ho.header.extra != e.shapeId) continue;
            cand.hops = 0u;
            cand.slotIdx = (uint16_t)e.slot;
            if (ek == CH_PIC_OWN_OVERFLOW) {
                if (ho.overflow == 0u || (ho.overflow & 7u) != 0u) continue;
                ChSmallValueArrayCell ovf;
                memcpy(&ovf, cage + ho.overflow, sizeof(ovf));
                if (ovf.header.kind != CH_CELL_SV_ARRAY || e.slot >= ovf.len) continue;
                memcpy(&slotSv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e.slot * 4u, 4);
            } else if (e.slot < ho.header.aux) {
                memcpy(&slotSv, cage + holderOff + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
            } else if (ek == CH_PIC_FN_OWN_INLINE && ho.overflow != 0u && (ho.overflow & 7u) == 0u) {
                uint32_t oi = e.slot - (uint32_t)ho.header.aux;
                ChSmallValueArrayCell ovf;
                memcpy(&ovf, cage + ho.overflow, sizeof(ovf));
                if (ovf.header.kind != CH_CELL_SV_ARRAY || oi >= ovf.len) continue;
                memcpy(&slotSv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4);
            } else {
                continue;
            }
            if (slotSv == CH_SV_EMPTY) continue;
        } else {
            continue;
        }

        if ((slotSv & CH_STAG_MASK) != CH_STAG_CLOSURE) continue;
        uint32_t clOff = slotSv & ~7u;
        if (clOff == 0u) continue;
        ChClosureCell cl;
        memcpy(&cl, cage + clOff, sizeof(cl));
        if (cl.header.kind != CH_CELL_CLOSURE) continue;
        uint32_t calleeFnId = cl.header.extra;
        if (calleeFnId >= vm->numFuncs) continue;
        cand.calleeFnId = calleeFnId;

        uint8_t cMut = 0, cNest = 0;
        /* L1i inlining budget: keep nested-allocating leaves compact (<= 20 bytecode words, e.g. sc_cons)
         * and let larger allocating helpers use baked 18-insn JIT-to-JIT direct calls instead! */
        if (jit_can_inline_leaf(vm, callerFm, rootCallerFnId, callerFnId, calleeFnId, 1, inlDepth, 0, 0u, cCanonTmp, &cMut, &cNest) &&
            !(cNest != 0u && cMut != 0u && vm->funcs[calleeFnId].codeLen > 20u)) {
            cand.isInlineLeaf = 1u;
            cand.isMutating = cMut;
            cand.hasNested = cNest;
        } else if (allowEagerCompile && inlDepth == 0u && jst != NULL) {
            const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
            if (cfm->aotFn == NULL && jst->compileDepth <= 1u && calleeFnId != callerFnId &&
                (cfm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
                cfm->code != NULL && cfm->codeLen > 0u && cfm->codeLen <= 256u &&
                cfm->code != chamois_interp_prep_stub_ptr() &&
                cfm->code != chamois_interp_empty_code_ptr() &&
                (cfm->pad1 & CH_FUNC_PAD1_REALM_MASK) == (callerFm->pad1 & CH_FUNC_PAD1_REALM_MASK)) {
                (void)chamois_jit_compile_fn(vm, calleeFnId);
            }
            cfm = &vm->funcs[calleeFnId];
            if ((cfm->pad0 & CH_FUNC_FLAG_JIT) != 0u && cfm->aotFn != NULL &&
                cfm->pad1 == (uint16_t)vm->padFast &&
                (cfm->closureFlags & CH_FLAG_CLASS_CTOR) == 0u &&
                argc <= cfm->numRegs && cfm->numRegs <= 255u) {
                cand.isDirectJit = 1u;
            }
        }
        if (cand.isInlineLeaf || cand.isDirectJit) {
            outCands[cnt++] = cand;
        }
    }
    return cnt;
}

/* Zero-C-call SmallValue unpacker for inlined leaves: input w0 (sv), output x0 (JSValue).
 * Clobbers ONLY x9, d0 (preserves x14, x15, x16, x17). Unknown/empty tags jump to bailColdIdx! */
static void jit_inl_unpack_sv(JitCtx *jc, JitBuf *b, uint32_t bailColdIdx) {
    e_and32_7(b, 9, 0);
    uint32_t brNotObj = e_cbnz32_raw(b, 9, 0);
    e_mov32(b, 0, 0);
    e_movk64(b, 0, 0xFFFEu, 3);
    uint32_t brDoneObj = e_b_raw(b, 0);

    patch_b19_local(b, brNotObj, b->len);
    e_cmp32_imm(b, 9, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 0, 0, 3);
    e_scvtf_d_w(b, 0, 0);
    e_fmov_x_d(b, 0, 0);
    uint32_t brDoneSmi = e_b_raw(b, 0);

    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 9, CH_STAG_BOXED_DOUBLE);
    uint32_t coldStart = jc->coldB.len;
    uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotBox, FIX_BC19, TGT_COLD, coldStart);
    e_and32_not7(b, 9, 0);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr64(b, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));

    JitBuf *cb = &jc->coldB;
    e_cmp32_imm(cb, 9, CH_STAG_IMMEDIATE);
    uint32_t brNotImm = e_bcond_raw(cb, A64_NE, 0);
    e_cmp32_imm(cb, 0, CH_SV_NULL);
    uint32_t brNotNull = e_bcond_raw(cb, A64_NE, 0);
    e_imm64(cb, 0, CH_ETAG_NULL);
    uint32_t brDoneNull = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotNull, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_UNDEFINED);
    uint32_t brNotUnd = e_bcond_raw(cb, A64_NE, 0);
    e_mov64(cb, 0, R_UNDEF);
    uint32_t brDoneUnd = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotUnd, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_FALSE);
    uint32_t brNotF = e_bcond_raw(cb, A64_NE, 0);
    e_imm64(cb, 0, CH_ETAG_FALSE);
    uint32_t brDoneF = e_b_raw(cb, 0);
    patch_b19_local(cb, brNotF, cb->len);
    e_cmp32_imm(cb, 0, CH_SV_TRUE);
    uint32_t brNotT = e_bcond_raw(cb, A64_NE, 0);
    jc_add_fixup(jc, 1, brNotT, FIX_BC19, TGT_COLD, bailColdIdx);
    e_imm64(cb, 0, CH_ETAG_TRUE);
    uint32_t brDoneT = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotImm, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_STRING);
    uint32_t brNotStr = e_bcond_raw(cb, A64_NE, 0);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFCu, 3);
    uint32_t brDoneStr = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotStr, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_CLOSURE);
    uint32_t brNotCl = e_bcond_raw(cb, A64_NE, 0);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFDu, 3);
    uint32_t brDoneCl = e_b_raw(cb, 0);

    patch_b19_local(cb, brNotCl, cb->len);
    e_cmp32_imm(cb, 9, CH_STAG_CELL);
    uint32_t brNotCell = e_bcond_raw(cb, A64_NE, 0);
    jc_add_fixup(jc, 1, brNotCell, FIX_BC19, TGT_COLD, bailColdIdx);
    e_and32_not7(cb, 0, 0);
    e_movk64(cb, 0, 0xFFFFu, 3);

    uint32_t coldDone = cb->len;
    patch_b26_local(cb, brDoneNull, coldDone);
    patch_b26_local(cb, brDoneUnd, coldDone);
    patch_b26_local(cb, brDoneF, coldDone);
    patch_b26_local(cb, brDoneT, coldDone);
    patch_b26_local(cb, brDoneStr, coldDone);
    patch_b26_local(cb, brDoneCl, coldDone);
    uint32_t brBack = e_b_raw(cb, 0);

    uint32_t doneIdx = b->len;
    patch_b26_local(b, brDoneObj, doneIdx);
    patch_b26_local(b, brDoneSmi, doneIdx);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, doneIdx);
}

/* Emit an inlined forward-DAG leaf callee directly into mainB (ZERO ChCallFrame, ZERO GC!).
 * Supports depth 0 (caller regs -> slice 0) and depth 1 (slice 0 -> slice 1).
 * On entry: x1 = thisVal, x14 = thisObjPtr (if !isClosureRecv), w15 = calleeClOff.
 * On return: stores result to dstReg and appends B26 jumps to outDoneBrs.
 * On any guard failure: jumps cleanly to bailColdIdx (which branches to dynFallback!). */
static void jit_emit_inlined_leaf(
    JitCtx *jc, JitBuf *b, ChVmState *vm,
    const ChFuncMeta *cfm, uint32_t calleeFnId,
    uint32_t dstReg, uint32_t recvReg, uint32_t argc,
    uint32_t uniqueThisShape, int isClosureRecv, uint32_t bailColdIdx,
    uint32_t sliceOff, int srcInInline, uint32_t srcSliceOff,
    int dstInInline, uint32_t dstSliceOff, uint32_t inlDepth,
    int isCtor, uint32_t ctorCap, int ctorReturnThisOnly,
    uint32_t outDoneBrs[32], uint32_t *outDoneCnt
) {
    #define inl_load(_jc, _b, _rt, _r)  inl_load_off((_b), (_rt), sliceOff, (_r))
    #define inl_store(_jc, _b, _rt, _r) inl_store_off((_b), (_rt), sliceOff, (_r))

    uint32_t cCanon[JIT_INL_MAX_WORDS];
    uint8_t cIsTgt[JIT_INL_MAX_WORDS + 1u];
    uint8_t cMustThrow[JIT_INL_MAX_WORDS + 1u];
    uint32_t cInsnPcs[JIT_INL_MAX_WORDS];
    uint32_t cInsnCnt = 0;
    uint32_t inlPcOff[JIT_INL_MAX_WORDS + 1u];
    memset(cIsTgt, 0, sizeof(cIsTgt));
    memset(cMustThrow, 0, sizeof(cMustThrow));
    const uint32_t cLen = cfm->codeLen;
    chamois_interp_unfuse_copy(cfm->code, cCanon, cLen);
    for (uint32_t p = 0; p < cLen; ) {
        cInsnPcs[cInsnCnt++] = p;
        uint32_t w = cCanon[p];
        uint32_t op = w & 0xFFu;
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            uint32_t tgt = p + 1u + (uint32_t)sbx;
            if (tgt < cLen) cIsTgt[tgt] = 1u;
        }
        p += jit_insn_words(w);
    }
    for (int32_t idx = (int32_t)cInsnCnt - 1; idx >= 0; idx--) {
        uint32_t p = cInsnPcs[idx];
        uint32_t w = cCanon[p];
        uint32_t op = w & 0xFFu;
        uint32_t nxt = p + jit_insn_words(w);
        if (op == CH_OP_THROW) cMustThrow[p] = 1u;
        else if (op == CH_OP_RET) cMustThrow[p] = 0u;
        else if (op == CH_OP_JMP) {
            uint32_t tgt = p + 1u + (uint32_t)(int32_t)(int16_t)(w >> 16);
            cMustThrow[p] = (tgt < cLen) ? cMustThrow[tgt] : 0u;
        } else if (op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            uint32_t tgt = p + 1u + (uint32_t)(int32_t)(int16_t)(w >> 16);
            cMustThrow[p] = (tgt < cLen && cMustThrow[tgt] && nxt < cLen && cMustThrow[nxt]) ? 1u : 0u;
        } else {
            cMustThrow[p] = (nxt < cLen) ? cMustThrow[nxt] : 0u;
        }
    }
    int hasLeafCtor = 0;
    if (!isCtor && inlDepth == 0u) {
        for (uint32_t idx = 0; idx < cInsnCnt; idx++) {
            uint32_t p = cInsnPcs[idx];
            if (!cMustThrow[p] && (cCanon[p] & 0xFFu) == CH_OP_CONSTRUCT) { hasLeafCtor = 1; break; }
        }
    }
    if (hasLeafCtor) {
        /* Save nurseryPtr once at leaf entry so any bailout (during or after CONSTRUCT) rolls back atomically! */
        e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_str32(b, 9, R_SP, sliceOff + 152u);
        uint32_t leafBailCold = jc->coldB.len;
        e_ldr32(&jc->coldB, 9, R_SP, sliceOff + 152u);
        e_str32(&jc->coldB, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_b_raw(&jc->coldB, (int32_t)bailColdIdx - (int32_t)jc->coldB.len);
        bailColdIdx = leafBailCold;
    }

    uint32_t freshAt[JIT_INL_MAX_WORDS];
    memset(freshAt, 0, sizeof(freshAt));
    uint32_t leafCtorCap = 0u;
    int prevWasMustThrow = 0;

    /* Save thisVal at sliceOff + 128; copy caller args -> inline regs; fill remaining with UNDEF */
    e_str64(b, 1, R_SP, sliceOff + 128u);
    uint32_t nCopy = (argc < cfm->numRegs) ? argc : cfm->numRegs;
    for (uint32_t k = 0; k < nCopy; k++) {
        if (srcInInline) inl_load_off(b, 0, srcSliceOff, recvReg + 1u + k);
        else e_load_reg(b, 0, recvReg + 1u + k);
        inl_store(jc, b, 0, k);
    }
    for (uint32_t k = nCopy; k < cfm->numRegs; k++) {
        inl_store(jc, b, R_UNDEF, k);
    }

    typedef struct { uint32_t srcIdx; uint32_t dstPc; uint8_t kind; } InlBr;
    InlBr inlBrs[64];
    uint32_t inlBrCnt = 0;

    /* Per-BB state inside inlined leaf:
     *   knownThisMask: bit r set iff cReg[r] == thisVal (and !isClosureRecv -> x14 is its ChObjectCell*)
     *   knownNumMask:  bit r set iff cReg[r] is proven IEEE-754 double (< R_TAGBASE)
     *   inlObjReg/inlObjShape: BB-cached non-this object pointer in x16, shapeId in w17!
     *   cRegGlob[r]: GET_GLOBAL IC provenance for Math.* detection */
    uint32_t knownThisMask = 0u;
    uint32_t knownNumMask = 0u;
    int32_t inlObjReg = -1;
    uint32_t inlObjShape = 0u;
    int32_t cRegGlob[JIT_INL_MAX_REGS];
    uint8_t cPeekValid[JIT_INL_MAX_REGS];
    uint32_t cPeekSv[JIT_INL_MAX_REGS];
    for (uint32_t r = 0; r < JIT_INL_MAX_REGS; r++) { cRegGlob[r] = -1; cPeekValid[r] = 0u; cPeekSv[r] = 0u; }

    #define INL_KILL(r) do { \
        uint32_t _rr = (r); \
        knownThisMask &= ~(1u << _rr); \
        knownNumMask &= ~(1u << _rr); \
        if ((int32_t)_rr == inlObjReg) { inlObjReg = -1; inlObjShape = 0u; } \
        if (_rr < JIT_INL_MAX_REGS) { cRegGlob[_rr] = -1; cPeekValid[_rr] = 0u; } \
    } while (0)

    #define INL_CLEAR_BB() do { \
        knownThisMask = 0u; knownNumMask = 0u; inlObjReg = -1; inlObjShape = 0u; \
        for (uint32_t _r = 0; _r < JIT_INL_MAX_REGS; _r++) { cRegGlob[_r] = -1; cPeekValid[_r] = 0u; } \
    } while (0)

    uint32_t p = 0;
    while (p < cLen) {
        if (cIsTgt[p]) INL_CLEAR_BB();
        inlPcOff[p] = b->len;
        uint32_t w = cCanon[p];
        uint32_t op = w & 0xFFu;
        if (cMustThrow[p]) {
            if (!prevWasMustThrow || cIsTgt[p]) {
                uint32_t brBail = e_b_raw(b, 0);
                jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
            }
            INL_CLEAR_BB();
            prevWasMustThrow = 1;
            p += jit_insn_words(w);
            continue;
        }
        prevWasMustThrow = 0;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        uint32_t rc = (w >> 24) & 0xFFu;
        uint32_t bx = w >> 16;
        int32_t sbx = (int32_t)(int16_t)(w >> 16);

        /* Peephole 1: LOAD_INT + CMP + JMP_FALSE/TRUE or LOAD_INT + ALU */
        if (op == CH_OP_LOAD_INT && p + 1u < cLen && !cIsTgt[p + 1u]) {
            uint32_t w2 = cCanon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            if (c2 == a && b2 != a) {
                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                    p + 2u < cLen && !cIsTgt[p + 2u] &&
                    ((cCanon[p + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (cCanon[p + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                    ((cCanon[p + 2u] >> 8) & 0xFFu) == a2 &&
                    jit_cmp_jmp_dead(cCanon, cLen, 0, p + 2u, a2) &&
                    (a2 == a || jit_reg_is_dead_at(cCanon, cLen, 0, p + 2u, a))) {
                    uint32_t w3 = cCanon[p + 2u];
                    uint32_t jmpOp = w3 & 0xFFu;
                    uint32_t tgtPc = (p + 2u) + 1u + (uint32_t)(int32_t)(int16_t)(w3 >> 16);
                    inl_load(jc, b, 0, b2);
                    if ((knownNumMask & (1u << b2)) == 0u) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, brSlow, FIX_BC19, TGT_COLD, bailColdIdx);
                        knownNumMask |= (1u << b2);
                    }
                    e_fmov_d_x(b, 0, 0);
                    if (sbx == 0) {
                        e_fcmp0(b, 0);
                    } else {
                        double immD = (double)sbx;
                        uint64_t immBits = 0; memcpy(&immBits, &immD, 8);
                        e_imm64(b, 1, immBits);
                        e_fmov_d_x(b, 1, 1);
                        e_fcmp(b, 0, 1);
                    }
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op2) : jit_fcmp_true_cond(op2);
                    if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                    else jc->fail = 1;
                    p += 3u;
                    continue;
                }
                if ((op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                    (a2 == a || jit_reg_is_dead_at(cCanon, cLen, 0, p + 2u, a))) {
                    inl_load(jc, b, 0, b2);
                    if ((knownNumMask & (1u << b2)) == 0u) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, brSlow, FIX_BC19, TGT_COLD, bailColdIdx);
                    }
                    e_fmov_d_x(b, 0, 0);
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL) {
                        if (sbx == 1) e_fmov_d_1(b, 1);
                        else {
                            double immD = (double)sbx;
                            uint64_t immBits = 0; memcpy(&immBits, &immD, 8);
                            e_imm64(b, 1, immBits); e_fmov_d_x(b, 1, 1);
                        }
                        if (op2 == CH_OP_ADD) e_fadd(b, 0, 0, 1);
                        else if (op2 == CH_OP_SUB) e_fsub(b, 0, 0, 1);
                        else e_fmul(b, 0, 0, 1);
                        e_fmov_x_d(b, 0, 0);
                    } else {
                        e_fjcvtzs(b, 9, 0);
                        uint32_t uimm = (uint32_t)(int32_t)sbx;
                        if (op2 == CH_OP_SHL) { uint32_t sh = uimm & 31u; if (sh) e_lsl32(b, 9, 9, sh); e_scvtf_d_w(b, 0, 9); }
                        else if (op2 == CH_OP_SHR) { uint32_t sh = uimm & 31u; if (sh) e_asr32(b, 9, 9, sh); e_scvtf_d_w(b, 0, 9); }
                        else if (op2 == CH_OP_USHR) { uint32_t sh = uimm & 31u; if (sh) e_lsr32(b, 9, 9, sh); e_ucvtf_d_w(b, 0, 9); }
                        else {
                            e_imm32(b, 10, uimm);
                            if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 9, 9, 10);
                            else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 9, 9, 10);
                            else e_eor32_reg(b, 9, 9, 10);
                            e_scvtf_d_w(b, 0, 9);
                        }
                        e_fmov_x_d(b, 0, 0);
                    }
                    inl_store(jc, b, 0, a2);
                    INL_KILL(a2);
                    knownNumMask |= (1u << a2);
                    p += 2u;
                    continue;
                }
            }
        }

        /* Peephole 1B: LOAD_IMM (undef/null/false/true) + EQ/NEQ/STRICT_EQ/STRICT_NEQ + JMP_FALSE/TRUE */
        if (op == CH_OP_LOAD_IMM && rb <= 3u && p + 2u < cLen && !cIsTgt[p + 1u] && !cIsTgt[p + 2u]) {
            uint32_t w2 = cCanon[p + 1u];
            uint32_t op2 = w2 & 0xFFu;
            uint32_t a2 = (w2 >> 8) & 0xFFu;
            uint32_t b2 = (w2 >> 16) & 0xFFu;
            uint32_t c2 = (w2 >> 24) & 0xFFu;
            int isStrictOp = (op2 == CH_OP_STRICT_EQ || op2 == CH_OP_STRICT_NEQ);
            int isLooseNull = (rb <= 1u && (op2 == CH_OP_EQ || op2 == CH_OP_NEQ));
            int matchOrder = ((c2 == a && b2 != a) || (b2 == a && c2 != a));
            if ((isStrictOp || isLooseNull) && matchOrder &&
                ((cCanon[p + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (cCanon[p + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                ((cCanon[p + 2u] >> 8) & 0xFFu) == a2 &&
                jit_cmp_jmp_dead(cCanon, cLen, 0, p + 2u, a2) &&
                (a2 == a || jit_reg_is_dead_at(cCanon, cLen, 0, p + 2u, a))) {
                uint32_t otherReg = (c2 == a) ? b2 : c2;
                uint32_t w3 = cCanon[p + 2u];
                uint32_t jmpOp = w3 & 0xFFu;
                uint32_t tgtPc = (p + 2u) + 1u + (uint32_t)(int32_t)(int16_t)(w3 >> 16);
                int eqMeansTake = (op2 == CH_OP_EQ || op2 == CH_OP_STRICT_EQ)
                    ? (jmpOp == CH_OP_JMP_TRUE) : (jmpOp == CH_OP_JMP_FALSE);
                inl_load(jc, b, 0, otherReg);
                if (isStrictOp) {
                    if (rb == 0u) e_cmp64(b, 0, R_UNDEF);
                    else {
                        uint64_t tag = (rb == 1u) ? CH_ETAG_NULL : (rb == 2u ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                        e_imm64(b, 9, tag);
                        e_cmp64(b, 0, 9);
                    }
                    uint32_t cond = eqMeansTake ? A64_EQ : A64_NE;
                    if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                    else jc->fail = 1;
                } else {
                    e_imm64(b, 9, CH_ETAG_NULL);
                    if (eqMeansTake) {
                        e_cmp64(b, 0, 9);
                        if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_bcond_raw(b, A64_EQ, 0), tgtPc, FIX_BC19 };
                        else jc->fail = 1;
                        e_cmp64(b, 0, R_UNDEF);
                        if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_bcond_raw(b, A64_EQ, 0), tgtPc, FIX_BC19 };
                        else jc->fail = 1;
                    } else {
                        e_cmp64(b, 0, 9);
                        uint32_t brF1 = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp64(b, 0, R_UNDEF);
                        uint32_t brF2 = e_bcond_raw(b, A64_EQ, 0);
                        if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                        else jc->fail = 1;
                        patch_b19_local(b, brF1, b->len);
                        patch_b19_local(b, brF2, b->len);
                    }
                }
                p += 3u;
                continue;
            }
        }

        /* Peephole 2: CMP + JMP_FALSE/TRUE */
        if (op >= CH_OP_LT && op <= CH_OP_STRICT_NEQ &&
            p + 1u < cLen && !cIsTgt[p + 1u] &&
            ((cCanon[p + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (cCanon[p + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
            ((cCanon[p + 1u] >> 8) & 0xFFu) == a &&
            jit_cmp_jmp_dead(cCanon, cLen, 0, p + 1u, a)) {
            uint32_t w2 = cCanon[p + 1u];
            uint32_t jmpOp = w2 & 0xFFu;
            uint32_t tgtPc = (p + 1u) + 1u + (uint32_t)(int32_t)(int16_t)(w2 >> 16);
            inl_load(jc, b, 0, rb);
            inl_load(jc, b, 1, rc);
            int bothKn = ((knownNumMask & (1u << rb)) != 0u) && ((knownNumMask & (1u << rc)) != 0u);
            if (!bothKn && (op == CH_OP_EQ || op == CH_OP_NEQ || op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ)) {
                int isStrict = (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ);
                int eqMeansTake = (op == CH_OP_EQ || op == CH_OP_STRICT_EQ)
                    ? (jmpOp == CH_OP_JMP_TRUE)
                    : (jmpOp == CH_OP_JMP_FALSE);
                uint32_t eqBrs[8], neBrs[8], eqCnt = 0, neCnt = 0;
                e_emit_eq_test(jc, b, isStrict, bailColdIdx, eqBrs, &eqCnt, neBrs, &neCnt);
                uint32_t takeBlk = b->len;
                if (eqMeansTake) { for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], takeBlk); }
                else { for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], takeBlk); }
                if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                else jc->fail = 1;
                uint32_t fallBlk = b->len;
                if (eqMeansTake) { for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], fallBlk); }
                else { for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], fallBlk); }
            } else {
                if ((knownNumMask & (1u << rb)) == 0u) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                if ((knownNumMask & (1u << rc)) == 0u) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                e_fmov_d_x(b, 0, 0);
                e_fmov_d_x(b, 1, 1);
                e_fcmp(b, 0, 1);
                uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op) : jit_fcmp_true_cond(op);
                if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
                else jc->fail = 1;
            }
            p += 2u;
            continue;
        }

        switch (op) {
            case CH_OP_NOP: break;
            case CH_OP_LOAD_INT: {
                if (sbx == 0) inl_store(jc, b, R_ZR, a);
                else {
                    double d = (double)sbx; uint64_t bits = 0; memcpy(&bits, &d, 8);
                    e_imm64(b, 0, bits); inl_store(jc, b, 0, a);
                }
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_LOAD_CONST: {
                double d = cfm->consts[bx]; uint64_t bits = 0; memcpy(&bits, &d, 8);
                e_imm64(b, 0, bits); inl_store(jc, b, 0, a);
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_LOAD_IMM: {
                if (rb == 0u) inl_store(jc, b, R_UNDEF, a);
                else {
                    uint64_t tag = (rb == 1u) ? CH_ETAG_NULL
                                 : (rb == 2u) ? CH_ETAG_FALSE
                                 : (rb == 3u) ? CH_ETAG_TRUE
                                 : (rb == 4u) ? CH_ETAG_EMPTY : CH_ETAG_UNDEFINED;
                    e_imm64(b, 0, tag); inl_store(jc, b, 0, a);
                }
                INL_KILL(a);
                break;
            }
            case CH_OP_LOAD_THIS: {
                e_ldr64(b, 0, R_SP, sliceOff + 128u);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                if (!isClosureRecv) knownThisMask |= (1u << a);
                break;
            }
            case CH_OP_MOVE: {
                if (a != rb) {
                    inl_load(jc, b, 0, rb);
                    inl_store(jc, b, 0, a);
                    int wasThis = (knownThisMask & (1u << rb)) != 0u;
                    int wasNum = (knownNumMask & (1u << rb)) != 0u;
                    int32_t wasGlob = (rb < JIT_INL_MAX_REGS) ? cRegGlob[rb] : -1;
                    uint8_t wasPV = (rb < JIT_INL_MAX_REGS) ? cPeekValid[rb] : 0u;
                    uint32_t wasPSv = (rb < JIT_INL_MAX_REGS) ? cPeekSv[rb] : 0u;
                    INL_KILL(a);
                    if (wasThis) knownThisMask |= (1u << a);
                    if (wasNum) knownNumMask |= (1u << a);
                    if (a < JIT_INL_MAX_REGS) {
                        cRegGlob[a] = wasGlob;
                        cPeekValid[a] = wasPV;
                        cPeekSv[a] = wasPSv;
                    }
                }
                break;
            }
            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: {
                inl_load(jc, b, 0, rb);
                inl_load(jc, b, 1, rc);
                if ((knownNumMask & (1u << rb)) == 0u) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                    knownNumMask |= (1u << rb);
                }
                if ((knownNumMask & (1u << rc)) == 0u) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                    knownNumMask |= (1u << rc);
                }
                e_fmov_d_x(b, 0, 0); e_fmov_d_x(b, 1, 1);
                if (op == CH_OP_ADD) e_fadd(b, 0, 0, 1);
                else if (op == CH_OP_SUB) e_fsub(b, 0, 0, 1);
                else if (op == CH_OP_MUL) e_fmul(b, 0, 0, 1);
                else e_fdiv(b, 0, 0, 1);
                e_fmov_x_d(b, 0, 0);
                inl_store(jc, b, 0, a);
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                inl_load(jc, b, 0, rb);
                inl_load(jc, b, 1, rc);
                if ((knownNumMask & (1u << rb)) == 0u) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                if ((knownNumMask & (1u << rc)) == 0u) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                e_fmov_d_x(b, 0, 0); e_fmov_d_x(b, 1, 1);
                e_fjcvtzs(b, 9, 0); e_fjcvtzs(b, 10, 1);
                if (op == CH_OP_BIT_AND)      { e_and32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_SHL)     { e_lslv32(b, 9, 9, 10);    e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_SHR)     { e_asrv32(b, 9, 9, 10);    e_scvtf_d_w(b, 0, 9); }
                else                          { e_lsrv32(b, 9, 9, 10);    e_ucvtf_d_w(b, 0, 9); }
                e_fmov_x_d(b, 0, 0);
                inl_store(jc, b, 0, a);
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_NEG: case CH_OP_BIT_NOT: case CH_OP_INC_REG: case CH_OP_DEC_REG: {
                uint32_t srcReg = (op == CH_OP_INC_REG || op == CH_OP_DEC_REG) ? a : rb;
                inl_load(jc, b, 0, srcReg);
                if ((knownNumMask & (1u << srcReg)) == 0u) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, brSlow, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                e_fmov_d_x(b, 0, 0);
                if (op == CH_OP_NEG) {
                    e_fneg(b, 0, 0); e_fcmp(b, 0, 0); e_fmov_x_d(b, 0, 0);
                    uint32_t brOk = e_bcond_raw(b, A64_VC, 0);
                    e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                    patch_b19_local(b, brOk, b->len);
                } else if (op == CH_OP_BIT_NOT) {
                    e_fjcvtzs(b, 9, 0); e_mvn32(b, 9, 9); e_scvtf_d_w(b, 0, 9); e_fmov_x_d(b, 0, 0);
                } else {
                    e_fmov_d_1(b, 1);
                    if (op == CH_OP_INC_REG) e_fadd(b, 0, 0, 1); else e_fsub(b, 0, 0, 1);
                    e_fmov_x_d(b, 0, 0);
                }
                inl_store(jc, b, 0, a);
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_NOT: {
                inl_load(jc, b, 0, rb);
                uint32_t tBrs[8], fBrs[8], tCnt = 0, fCnt = 0;
                e_emit_truthy_test(jc, b, bailColdIdx, tBrs, &tCnt, fBrs, &fCnt);
                uint32_t tBlk = b->len;
                for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], tBlk);
                e_imm64(b, 0, CH_ETAG_FALSE); inl_store(jc, b, 0, a);
                uint32_t brDone = e_b_raw(b, 0);
                uint32_t fBlk = b->len;
                for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fBlk);
                e_imm64(b, 0, CH_ETAG_TRUE); inl_store(jc, b, 0, a);
                patch_b26_local(b, brDone, b->len);
                INL_KILL(a);
                break;
            }
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                inl_load(jc, b, 0, rb);
                inl_load(jc, b, 1, rc);
                int bothKn = ((knownNumMask & (1u << rb)) != 0u) && ((knownNumMask & (1u << rc)) != 0u);
                if (!bothKn && (op == CH_OP_EQ || op == CH_OP_NEQ || op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ)) {
                    int isStrict = (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ);
                    int eqIsTrue = (op == CH_OP_EQ || op == CH_OP_STRICT_EQ);
                    uint32_t eqBrs[8], neBrs[8], eqCnt = 0, neCnt = 0;
                    e_emit_eq_test(jc, b, isStrict, bailColdIdx, eqBrs, &eqCnt, neBrs, &neCnt);
                    uint32_t eqBlk = b->len;
                    for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], eqBlk);
                    e_imm64(b, 0, eqIsTrue ? CH_ETAG_TRUE : CH_ETAG_FALSE);
                    inl_store(jc, b, 0, a);
                    uint32_t brDone = e_b_raw(b, 0);
                    uint32_t neBlk = b->len;
                    for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], neBlk);
                    e_imm64(b, 0, eqIsTrue ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                    inl_store(jc, b, 0, a);
                    patch_b26_local(b, brDone, b->len);
                } else {
                    if ((knownNumMask & (1u << rb)) == 0u) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                    }
                    if ((knownNumMask & (1u << rc)) == 0u) {
                        e_cmp64(b, 1, R_TAGBASE);
                        uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                    }
                    e_fmov_d_x(b, 0, 0); e_fmov_d_x(b, 1, 1); e_fcmp(b, 0, 1);
                    e_imm64(b, 9, CH_ETAG_TRUE); e_imm64(b, 10, CH_ETAG_FALSE);
                    e_csel64(b, 0, 9, 10, jit_fcmp_true_cond(op));
                    inl_store(jc, b, 0, a);
                }
                INL_KILL(a);
                break;
            }
            case CH_OP_INSTANCEOF: {
                inl_load(jc, b, 0, rb);
                inl_load(jc, b, 1, rc);
                uint32_t tBrs[4], fBrs[4], tCnt = 0, fCnt = 0;
                e_emit_instanceof_test(jc, b, bailColdIdx, tBrs, &tCnt, fBrs, &fCnt);
                uint32_t tBlk = b->len;
                for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], tBlk);
                e_imm64(b, 0, CH_ETAG_TRUE); inl_store(jc, b, 0, a);
                uint32_t brDone = e_b_raw(b, 0);
                uint32_t fBlk = b->len;
                for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fBlk);
                e_imm64(b, 0, CH_ETAG_FALSE); inl_store(jc, b, 0, a);
                patch_b26_local(b, brDone, b->len);
                INL_KILL(a);
                break;
            }
            case CH_OP_JMP: {
                uint32_t tgtPc = p + 1u + (uint32_t)sbx;
                if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                else jc->fail = 1;
                INL_CLEAR_BB();
                break;
            }
            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: {
                uint32_t tgtPc = p + 1u + (uint32_t)sbx;
                int jumpOnTrue = (op == CH_OP_JMP_TRUE);
                inl_load(jc, b, 0, a);
                uint32_t tBrs[8], fBrs[8], tCnt = 0, fCnt = 0;
                e_emit_truthy_test(jc, b, bailColdIdx, tBrs, &tCnt, fBrs, &fCnt);
                uint32_t takeBlk = b->len;
                if (jumpOnTrue) { for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], takeBlk); }
                else { for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], takeBlk); }
                if (inlBrCnt < 64u) inlBrs[inlBrCnt++] = (InlBr){ e_b_raw(b, 0), tgtPc, FIX_B26 };
                else jc->fail = 1;
                uint32_t fallBlk = b->len;
                if (jumpOnTrue) { for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fallBlk); }
                else { for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], fallBlk); }
                break;
            }
            case CH_OP_GET_PROP: {
                uint32_t ic = cCanon[p + 1u] >> 16;
                const ChPic4 *pic = &cfm->ics[ic];
                int isThisObj = (!isClosureRecv && (knownThisMask & (1u << rb)) != 0u);
                /* Ultra-fast 0-check path when `this` has a unique guarded shape matching baked OWN_INLINE! */
                int matchedUnique = 0;
                if (isThisObj && uniqueThisShape != 0u) {
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = pic->entries[k];
                        if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        uint32_t ek = e.kindEpoch & 0xFFu;
                        if (e.shapeId == uniqueThisShape && ek == CH_PIC_OWN_INLINE && e.slot < 256u) {
                            e_ldr32(b, 0, 14, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                            matchedUnique = 1;
                            break;
                        } else if (e.shapeId == uniqueThisShape && ek == CH_PIC_OWN_OVERFLOW && e.slot < 256u) {
                            e_ldr32(b, 9, 14, (uint32_t)offsetof(ChObjectCell, overflow));
                            uint32_t brNo = e_cbz32_raw(b, 9, 0);
                            jc_add_fixup(jc, 0, brNo, FIX_BC19, TGT_COLD, bailColdIdx);
                            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                            e_ldr32(b, 0, 9, (uint32_t)sizeof(ChSmallValueArrayCell) + e.slot * 4u);
                            matchedUnique = 1;
                            break;
                        }
                    }
                }
                if (!matchedUnique) {
                    uint32_t ptrReg = 10u;
                    uint32_t shReg = 11u;
                    int skipShapeCheck = 0;
                    if (isThisObj) {
                        ptrReg = 14u;
                        e_ldr32(b, 11, 14, (uint32_t)offsetof(ChCellHeader, extra));
                    } else if ((int32_t)rb == inlObjReg) {
                        ptrReg = 16u;
                        shReg = 17u;
                        if (inlObjShape != 0u) {
                            for (uint32_t k = 0; k < 4u; k++) {
                                const ChPicEntry e = pic->entries[k];
                                if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                                uint32_t ek = e.kindEpoch & 0xFFu;
                                if (e.shapeId == inlObjShape && ek == CH_PIC_OWN_INLINE && e.slot < 256u) {
                                    e_ldr32(b, 0, 16, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                                    skipShapeCheck = 1;
                                    break;
                                }
                            }
                        }
                    } else {
                        inl_load(jc, b, 0, rb);
                        e_lsr64(b, 9, 0, 48);
                        e_cmp32_val(b, 9, 0xFFFEu, 10);
                        uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                        jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                        e_mov32(b, 9, 0);
                        uint32_t br2 = e_cbz32_raw(b, 9, 0);
                        jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 16, R_CAGE, 9, 0);
                        e_ldr8(b, 9, 16, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                        uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                        jc_add_fixup(jc, 0, br3, FIX_BC19, TGT_COLD, bailColdIdx);
                        e_ldr32(b, 17, 16, (uint32_t)offsetof(ChCellHeader, extra));
                        ptrReg = 16u;
                        shReg = 17u;
                        inlObjReg = (int32_t)rb;
                        inlObjShape = 0u;
                    }
                    if (!skipShapeCheck) {
                        uint32_t hitBrs[4]; uint32_t hitCnt = 0; uint32_t monoShape = 0u;
                        for (uint32_t k = 0; k < 4u; k++) {
                            const ChPicEntry e = pic->entries[k];
                            if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                            uint32_t ek = e.kindEpoch & 0xFFu;
                            if (ek == CH_PIC_OWN_INLINE && e.slot < 256u) {
                                e_cmp32_val(b, shReg, e.shapeId, 9);
                                uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                                e_ldr32(b, 0, ptrReg, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                                hitBrs[hitCnt++] = e_b_raw(b, 0);
                                patch_b19_local(b, brMiss, b->len);
                                monoShape = (hitCnt == 1u) ? e.shapeId : 0u;
                            } else if (ek == CH_PIC_OWN_OVERFLOW && e.slot < 256u) {
                                e_cmp32_val(b, shReg, e.shapeId, 9);
                                uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                                e_ldr32(b, 9, ptrReg, (uint32_t)offsetof(ChObjectCell, overflow));
                                uint32_t brNo = e_cbz32_raw(b, 9, 0);
                                jc_add_fixup(jc, 0, brNo, FIX_BC19, TGT_COLD, bailColdIdx);
                                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                                e_ldr32(b, 0, 9, (uint32_t)sizeof(ChSmallValueArrayCell) + e.slot * 4u);
                                hitBrs[hitCnt++] = e_b_raw(b, 0);
                                patch_b19_local(b, brMiss, b->len);
                                monoShape = (hitCnt == 1u) ? e.shapeId : 0u;
                            }
                        }
                        uint32_t brBail = e_b_raw(b, 0);
                        jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                        for (uint32_t k = 0; k < hitCnt; k++) patch_b26_local(b, hitBrs[k], b->len);
                        if (!isThisObj && (int32_t)rb == inlObjReg && monoShape != 0u) inlObjShape = monoShape;
                    }
                }
                uint8_t prevV = (rb < JIT_INL_MAX_REGS) ? cPeekValid[rb] : 0u;
                uint32_t prevSv = (rb < JIT_INL_MAX_REGS) ? cPeekSv[rb] : 0u;
                jit_inl_unpack_sv(jc, b, bailColdIdx);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                if (a < JIT_INL_MAX_REGS && prevV) {
                    uint32_t psv = 0;
                    if (jit_peek_prop_sv(vm, prevSv, &cfm->ics[ic], &psv)) {
                        cPeekValid[a] = 1u; cPeekSv[a] = psv;
                    }
                }
                break;
            }
            case CH_OP_SET_PROP: {
                uint32_t ic = cCanon[p + 1u] >> 16;
                const ChPic4 *pic = &cfm->ics[ic];
                int isFreshNurserySet = isCtor || (leafCtorCap > 0u && a < JIT_INL_MAX_REGS && (freshAt[p] & (1u << a)) != 0u);
                if (isFreshNurserySet) {
                    /* Fresh nursery object (`this` in x14 for isCtor, or freshly constructed reg `a` in x10):
                     * zero write barriers, supports ADD_INLINE / ADD_INLINE_PROTO / OWN_INLINE + nursery double boxing!
                     * Any bailout jumps to bailColdIdx which restores vm->nurseryPtr atomically! */
                    uint32_t ptrReg = 14u;
                    uint32_t effCap = ctorCap;
                    if (!isCtor) {
                        inl_load(jc, b, 0, a);
                        e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                        ptrReg = 10u;
                        effCap = leafCtorCap;
                    }
                    e_ldr32(b, 11, ptrReg, (uint32_t)offsetof(ChCellHeader, extra));
                    uint32_t hitAddBrs[4]; uint32_t hitAddCnt = 0;
                    uint32_t hitOwnBrs[4]; uint32_t hitOwnCnt = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = pic->entries[k];
                        uint32_t ek = e.kindEpoch & 0xFFu;
                        if (ek == CH_PIC_EMPTY || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        uint32_t ep = e.kindEpoch >> 8;
                        if (ek == CH_PIC_ADD_INLINE && ep == vm->picEpoch && e.slot < effCap && e.aux != 0u) {
                            e_cmp32_val(b, 11, e.shapeId, 9);
                            uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                            e_imm32(b, 13, e.slot);
                            e_imm32(b, 16, e.aux);
                            hitAddBrs[hitAddCnt++] = e_b_raw(b, 0);
                            patch_b19_local(b, brMiss, b->len);
                        } else if (ek == CH_PIC_ADD_INLINE_PROTO && ep == vm->picEpoch &&
                                   (e.slot & 0xFFu) < effCap && (e.slot >> 8) != 0u) {
                            e_cmp32_val(b, 11, e.shapeId, 9);
                            uint32_t brMiss1 = e_bcond_raw(b, A64_NE, 0);
                            e_ldr32(b, 9, ptrReg, (uint32_t)offsetof(ChObjectCell, proto));
                            e_cmp32_val(b, 9, e.aux, 12);
                            uint32_t brMiss2 = e_bcond_raw(b, A64_NE, 0);
                            e_imm32(b, 13, e.slot & 0xFFu);
                            e_imm32(b, 16, e.slot >> 8);
                            hitAddBrs[hitAddCnt++] = e_b_raw(b, 0);
                            patch_b19_local(b, brMiss1, b->len);
                            patch_b19_local(b, brMiss2, b->len);
                        } else if (ek == CH_PIC_OWN_INLINE && e.slot < effCap) {
                            e_cmp32_val(b, 11, e.shapeId, 9);
                            uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                            e_imm32(b, 13, e.slot);
                            e_movz32(b, 16, 0, 0);
                            hitOwnBrs[hitOwnCnt++] = e_b_raw(b, 0);
                            patch_b19_local(b, brMiss, b->len);
                        }
                    }
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                    uint32_t storeBlk = b->len;
                    for (uint32_t k = 0; k < hitAddCnt; k++) patch_b26_local(b, hitAddBrs[k], storeBlk);
                    for (uint32_t k = 0; k < hitOwnCnt; k++) patch_b26_local(b, hitOwnBrs[k], storeBlk);
                    inl_load(jc, b, 1, rb);
                    /* Pack into SmallValue (boxes doubles into nursery with CH_FLAG_BOXED_OWNED; preserves x10, x12..x16) */
                    e_pack_sv_inline(jc, b, bailColdIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 0xFFu);
                    e_add64_imm(b, 9, ptrReg, (uint32_t)sizeof(ChObjectCell));
                    e_str32_idx(b, 2, 9, 13);
                    if (hitAddCnt > 0u) {
                        uint32_t brSkipSh = 0;
                        if (hitOwnCnt > 0u) brSkipSh = e_cbz32_raw(b, 16, 0);
                        e_str32(b, 16, ptrReg, (uint32_t)offsetof(ChCellHeader, extra));
                        if (hitOwnCnt > 0u) patch_b19_local(b, brSkipSh, b->len);
                    }
                    inlObjReg = -1; inlObjShape = 0u;
                    break;
                }
                /* Terminal no-alloc CH_PIC_OWN_INLINE store: bails BEFORE writing if anything needs alloc/WB! */
                int isThisObj = (!isClosureRecv && (knownThisMask & (1u << a)) != 0u);
                uint32_t ptrReg = 10u;
                if (isThisObj) {
                    ptrReg = 14u;
                } else {
                    inl_load(jc, b, 0, a);
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_mov32(b, 9, 0);
                    uint32_t br2 = e_cbz32_raw(b, 9, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                    uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, br3, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                e_ldr8(b, 12, ptrReg, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x60(b, 12); /* CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS */
                uint32_t brFr = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brFr, FIX_BC19, TGT_COLD, bailColdIdx);
                e_tst32_0x01(b, 12); /* CH_FLAG_PROTO_HOLDER */
                uint32_t brPh = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brPh, FIX_BC19, TGT_COLD, bailColdIdx);

                int matchedUnique = 0;
                uint32_t uniqueSlot = 0;
                if (isThisObj && uniqueThisShape != 0u) {
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = pic->entries[k];
                        if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        if (e.shapeId == uniqueThisShape && (e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                            matchedUnique = 1; uniqueSlot = e.slot; break;
                        }
                    }
                }
                if (matchedUnique) {
                    e_imm32(b, 13, uniqueSlot);
                } else {
                    e_ldr32(b, 11, ptrReg, (uint32_t)offsetof(ChCellHeader, extra));
                    uint32_t hitBrs[4]; uint32_t hitCnt = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        const ChPicEntry e = pic->entries[k];
                        if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                        if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                            e_cmp32_val(b, 11, e.shapeId, 9);
                            uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                            e_imm32(b, 13, e.slot);
                            hitBrs[hitCnt++] = e_b_raw(b, 0);
                            patch_b19_local(b, brMiss, b->len);
                        }
                    }
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                    for (uint32_t k = 0; k < hitCnt; k++) patch_b26_local(b, hitBrs[k], b->len);
                }
                inl_load(jc, b, 1, rb);
                /* Check in-place CH_FLAG_BOXED_OWNED double overwrite first! */
                e_cmp64(b, 1, R_TAGBASE);
                uint32_t brNotNum = e_bcond_raw(b, A64_HS, 0);
                e_add64_imm(b, 9, ptrReg, (uint32_t)sizeof(ChObjectCell));
                e_ldr32_idx(b, 9, 9, 13);
                e_and32_7(b, 11, 9);
                e_cmp32_imm(b, 11, CH_STAG_BOXED_DOUBLE);
                uint32_t brNotOldBox = e_bcond_raw(b, A64_NE, 0);
                e_and32_not7(b, 9, 9);
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x40(b, 11);
                uint32_t brNotOwned = e_bcond_raw(b, A64_EQ, 0);
                e_str64(b, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
                uint32_t brDoneInPlace = e_b_raw(b, 0);

                uint32_t packBlk = b->len;
                patch_b19_local(b, brNotNum, packBlk);
                patch_b19_local(b, brNotOldBox, packBlk);
                patch_b19_local(b, brNotOwned, packBlk);
                e_pack_sv_noalloc(jc, b, bailColdIdx);
                e_emit_wb_guard(jc, b, ptrReg, 12, bailColdIdx);
                e_add64_imm(b, 9, ptrReg, (uint32_t)sizeof(ChObjectCell));
                e_str32_idx(b, 2, 9, 13);
                patch_b26_local(b, brDoneInPlace, b->len);
                break;
            }
            case CH_OP_NEW_ARRAY: {
                /* Empty nursery array inside inlined constructor (rolled back atomically on bailout!) */
                const uint32_t cap = 4u;
                const uint32_t arrSize = (uint32_t)sizeof(ChArrayCell); /* 16 */
                const uint32_t storSize = (rc == CH_ELEM_PACKED_DOUBLE)
                    ? (uint32_t)(sizeof(ChDoubleArrayCell) + cap * 8u)
                    : (uint32_t)(sizeof(ChSmallValueArrayCell) + cap * 4u);
                const uint32_t totalSize = arrSize + storSize;
                e_ldr32(b, 0, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add32_imm(b, 9, 0, totalSize);
                e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                e_cmp32(b, 9, 10);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HI, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_add32_imm(b, 12, 0, arrSize);
                uint64_t arrHdr = (uint64_t)CH_CELL_ARRAY | ((uint64_t)rc << 16);
                e_imm64(b, 11, arrHdr);
                e_str64(b, 11, 10, 0);
                e_str32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                e_str32(b, 11, 10, (uint32_t)offsetof(ChArrayCell, proto));
                uint32_t storKind = (rc == CH_ELEM_PACKED_DOUBLE) ? CH_CELL_DOUBLE_ARRAY : CH_CELL_SV_ARRAY;
                uint64_t storHdr = (uint64_t)storKind | ((uint64_t)cap << 32);
                e_imm64(b, 11, storHdr);
                e_str64(b, 11, 10, arrSize);
                e_str64(b, R_ZR, 10, arrSize + 8u); /* stor.len = 0, stor.pad = 0 (expando = 0!) */
                if (rc == CH_ELEM_PACKED_SV) {
                    uint64_t empty2 = ((uint64_t)CH_SV_EMPTY << 32) | (uint64_t)CH_SV_EMPTY;
                    e_imm64(b, 11, empty2);
                    e_str64(b, 11, 10, arrSize + (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str64(b, 11, 10, arrSize + (uint32_t)sizeof(ChSmallValueArrayCell) + 8u);
                }
                e_mov32(b, 0, 0);
                e_movk64(b, 0, 0xFFFEu, 3);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                break;
            }
            case CH_OP_GET_GLOBAL: {
                uint32_t ic = cCanon[p + 1u] >> 16;
                const ChPicEntry e = cfm->ics[ic].entries[0];
                uint32_t ek = e.kindEpoch & 0xFFu;
                uint32_t vmOff = (ek == CH_PIC_OWN_INLINE || ek == CH_PIC_OWN_OVERFLOW)
                    ? (uint32_t)offsetof(ChVmState, globalObj)
                    : (uint32_t)offsetof(ChVmState, globalLexEnv);
                e_ldr32(b, 10, R_VM, vmOff);
                uint32_t brZ = e_cbz32_raw(b, 10, 0);
                jc_add_fixup(jc, 0, brZ, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp32_val(b, 9, e.shapeId, 11);
                uint32_t brSh = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brSh, FIX_BC19, TGT_COLD, bailColdIdx);
                if (ek == CH_PIC_OWN_OVERFLOW || ek == CH_PIC_GLOBAL_LEX_OVERFLOW) {
                    e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                    uint32_t brNo = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(jc, 0, brNo, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 0, 10, (uint32_t)sizeof(ChSmallValueArrayCell) + e.slot * 4u);
                } else {
                    e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                }
                if (ek == CH_PIC_GLOBAL_LEX_INLINE || ek == CH_PIC_GLOBAL_LEX_OVERFLOW) {
                    e_cmp32_imm(b, 0, CH_SV_EMPTY);
                    uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                jit_inl_unpack_sv(jc, b, bailColdIdx);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                if (a < JIT_INL_MAX_REGS) {
                    cRegGlob[a] = (int32_t)ic;
                    uint32_t gsv = 0;
                    if (jit_peek_global_sv(vm, &cfm->ics[ic], &gsv)) {
                        cPeekValid[a] = 1u; cPeekSv[a] = gsv;
                    }
                }
                break;
            }
            case CH_OP_CONSTRUCT: {
                /* Atomic depth-1 watermark-rollback constructor inside depth-0 leaf or outer ctor!
                 * Both callers already saved origNurseryPtr at [sp, sliceOff + 152u] and pointed bailColdIdx
                 * to the rollback stub, so every guard miss or nested bailout rolls back atomically! */
                JitCtorCand subCc;
                if (inlDepth != 0u || rb >= JIT_INL_MAX_REGS || !cPeekValid[rb] ||
                    !jit_resolve_ctor_cand(vm, cfm, jc->curFnId, cPeekSv[rb], 1u, &subCc) || subCc.hasNested != 0u) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                    break;
                }

                /* Pre-alloc guards jump to bailColdIdx (restores origNurseryPtr atomically!) */
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
                e_cmp32_val(b, 9, subCc.bakedEpoch, 10);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, padFast));
                e_cmp32_val(b, 9, (uint32_t)vm->funcs[subCc.wrapperFnId].pad1, 10);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                inl_load(jc, b, 0, rb);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFDu, 10);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_mov32(b, 2, 0);
                jc_add_fixup(jc, 0, e_cbz32_raw(b, 2, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_uxtw(b, 10, R_CAGE, 2, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(b, 9);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp32_val(b, 3, subCc.wrapperFnId, 9);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 5, 10, (uint32_t)offsetof(ChClosureCell, env));
                jc_add_fixup(jc, 0, e_cbz32_raw(b, 5, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                /* Save outer x14/x15 before using them for nested ctor */
                e_str64(b, 14, R_SP, sliceOff + 136u);
                e_str64(b, 15, R_SP, sliceOff + 144u);
                if (subCc.isWrapper) {
                    e_add64_uxtw(b, 11, R_CAGE, 5, 0);
                    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, subCc.protoShape, 12);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    if (subCc.initIsOverflow) {
                        e_ldr32(b, 11, 11, (uint32_t)offsetof(ChObjectCell, overflow));
                        jc_add_fixup(jc, 0, e_cbz32_raw(b, 11, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                        e_ldr32(b, 9, 11, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                        e_cmp32_val(b, 9, (uint32_t)subCc.initSlot, 12);
                        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_LS, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_ldr32(b, 0, 11, (uint32_t)sizeof(ChSmallValueArrayCell) + (uint32_t)subCc.initSlot * 4u);
                    } else {
                        e_ldr32(b, 0, 11, (uint32_t)sizeof(ChObjectCell) + (uint32_t)subCc.initSlot * 4u);
                    }
                    e_and32_7(b, 9, 0);
                    e_cmp32_imm(b, 9, CH_STAG_CLOSURE);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_and32_not7(b, 15, 0);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 15, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 11, R_CAGE, 15, 0);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, subCc.initFnId, 12);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChClosureCell, pad));
                    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x40(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, functionProto));
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 11, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, subCc.fnProtoShape, 12);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 11, 11, (uint32_t)sizeof(ChObjectCell) + (uint32_t)subCc.applySlot * 4u);
                    e_and32_7(b, 9, 11);
                    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 11, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_NATIVE_FN);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr16(b, 9, 11, (uint32_t)offsetof(ChCellHeader, aux));
                    e_cmp32_imm(b, 9, CH_NATIVE_FAST_FN_APPLY);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                } else {
                    e_mov32(b, 15, 2);
                }

                uint32_t cCap = (uint32_t)subCc.ctorCap;
                uint32_t cObjSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cCap * 4u + 7u) & ~7u);
                e_ldr32(b, 6, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add32_imm(b, 9, 6, cObjSize);
                e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                e_cmp32(b, 9, 10);
                jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HI, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add64_uxtw(b, 14, R_CAGE, 6, 0);
                uint64_t objHdr = (uint64_t)CH_CELL_OBJECT | ((uint64_t)cCap << 16);
                e_imm64(b, 9, objHdr);
                e_str64(b, 9, 14, 0);
                e_str32(b, R_ZR, 14, (uint32_t)offsetof(ChObjectCell, overflow));
                e_str32(b, 5, 14, (uint32_t)offsetof(ChObjectCell, proto));
                uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                e_imm64(b, 9, undef2);
                uint32_t s = 0;
                for (; s + 1u < cCap; s += 2u) e_str64(b, 9, 14, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                if (s < cCap) e_str32(b, 9, 14, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                e_mov32(b, 1, 6);
                e_movk64(b, 1, 0xFFFEu, 3);

                uint32_t subDoneBrs[32]; uint32_t subDoneCnt = 0;
                jit_emit_inlined_leaf(
                    jc, b, vm, &vm->funcs[subCc.initFnId], subCc.initFnId,
                    a, rb, rc, 0u, 0, bailColdIdx,
                    sliceOff + 160u, 1, sliceOff, 1, sliceOff, 1u,
                    1, cCap, (int)subCc.returnThisOnly,
                    subDoneBrs, &subDoneCnt);
                for (uint32_t di = 0; di < subDoneCnt; di++) patch_b26_local(b, subDoneBrs[di], b->len);
                e_ldr64(b, 14, R_SP, sliceOff + 136u);
                e_ldr64(b, 15, R_SP, sliceOff + 144u);
                inlObjReg = -1; inlObjShape = 0u;
                INL_KILL(a);
                if (!isCtor && subCc.returnThisOnly != 0u && a < JIT_INL_MAX_REGS) {
                    leafCtorCap = cCap;
                    jit_propagate_fresh_ctor(cCanon, cLen, p, a, freshAt);
                }
                break;
            }
            case CH_OP_GET_UPVAL: {
                e_add64_uxtw(b, 9, R_CAGE, 15, 0);
                e_ldr32(b, 0, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                jit_inl_unpack_sv(jc, b, bailColdIdx);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                break;
            }
            case CH_OP_LOAD_CELL: {
                inl_load(jc, b, 9, rb);
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr32(b, 0, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                e_cmp32_imm(b, 0, CH_SV_EMPTY);
                uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(jc, 0, brTdz, FIX_BC19, TGT_COLD, bailColdIdx);
                jit_inl_unpack_sv(jc, b, bailColdIdx);
                inl_store(jc, b, 0, a);
                INL_KILL(a);
                break;
            }
            case CH_OP_GET_LENGTH: {
                inl_load(jc, b, 0, rb);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotObj, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotArr, FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_ucvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                inl_store(jc, b, 0, a);
                INL_KILL(a); knownNumMask |= (1u << a);
                break;
            }
            case CH_OP_GET_ELEM: {
                inl_load(jc, b, 0, rb);
                inl_load(jc, b, 1, rc);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                if ((knownNumMask & (1u << rc)) == 0u) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                }
                e_fmov_d_x(b, 0, 1);
                e_fjcvtzs(b, 11, 0);
                uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, br3, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brNotArr, FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(b, 12); /* CH_FLAG_ARRAY_HAS_PROPS */
                uint32_t brHp = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brHp, FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp32(b, 12, R_ZR);
                uint32_t brBigL = e_bcond_raw(b, A64_LT, 0);
                jc_add_fixup(jc, 0, brBigL, FIX_BC19, TGT_COLD, bailColdIdx);
                e_cmp32(b, 11, 12);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailColdIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                uint32_t brNs = e_cbz32_raw(b, 12, 0);
                jc_add_fixup(jc, 0, brNs, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_uxtw(b, 12, R_CAGE, 12, 0);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brIsSv = e_cbnz32_raw(b, 9, 0);

                e_ldr32(b, 9, 12, (uint32_t)offsetof(ChDoubleArrayCell, len));
                e_cmp32(b, 11, 9);
                uint32_t brDOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brDOob, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_imm(b, 12, 12, (uint32_t)sizeof(ChDoubleArrayCell));
                e_ldr64_idx(b, 0, 12, 11);
                inl_store(jc, b, 0, a);
                uint32_t brDoneD = e_b_raw(b, 0);

                patch_b19_local(b, brIsSv, b->len);
                e_ldr32(b, 9, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                e_cmp32(b, 11, 9);
                uint32_t brSOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brSOob, FIX_BC19, TGT_COLD, bailColdIdx);
                e_add64_imm(b, 12, 12, (uint32_t)sizeof(ChSmallValueArrayCell));
                e_ldr32_idx(b, 0, 12, 11);
                e_cmp32_imm(b, 0, CH_SV_EMPTY);
                uint32_t brHole = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(jc, 0, brHole, FIX_BC19, TGT_COLD, bailColdIdx);
                jit_inl_unpack_sv(jc, b, bailColdIdx);
                inl_store(jc, b, 0, a);

                patch_b26_local(b, brDoneD, b->len);
                INL_KILL(a);
                break;
            }
            case CH_OP_CALL_METHOD: {
                uint32_t ic = cCanon[p + 1u] >> 16;
                uint32_t mathId = (rc == 1u) ? jit_peek_math_fast_id(vm, cfm, ic, (rb < JIT_INL_MAX_REGS) ? cRegGlob[rb] : -1) : 0u;
                uint32_t apShape = 0, apSlot = 0;
                if (mathId != 0u) {
                    /* 1-arg Math.sqrt / abs / floor / ceil / trunc inside inlined leaf! */
                    const ChPicEntry e = cfm->ics[ic].entries[0];
                    uint32_t ek = e.kindEpoch & 0xFFu;
                    inl_load(jc, b, 0, rb);
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_mov32(b, 9, 0);
                    uint32_t br2 = e_cbz32_raw(b, 9, 0);
                    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                    uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, br3, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, e.shapeId, 11);
                    uint32_t brSh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brSh, FIX_BC19, TGT_COLD, bailColdIdx);
                    if (ek == CH_PIC_OWN_OVERFLOW) {
                        e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                        uint32_t brNo = e_cbz32_raw(b, 10, 0);
                        jc_add_fixup(jc, 0, brNo, FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                        e_ldr32(b, 0, 10, (uint32_t)sizeof(ChSmallValueArrayCell) + e.slot * 4u);
                    } else {
                        e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                    }
                    e_and32_7(b, 9, 0);
                    uint32_t brNotO = e_cbnz32_raw(b, 9, 0);
                    jc_add_fixup(jc, 0, brNotO, FIX_BC19, TGT_COLD, bailColdIdx);
                    uint32_t brZ = e_cbz32_raw(b, 0, 0);
                    jc_add_fixup(jc, 0, brZ, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 9, R_CAGE, 0, 0);
                    e_ldr8(b, 10, 9, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10, CH_CELL_NATIVE_FN);
                    uint32_t brNf = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brNf, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 10, 9, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 10);
                    uint32_t brJsi = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brJsi, FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr16(b, 10, 9, (uint32_t)offsetof(ChCellHeader, aux));
                    e_cmp32_imm(b, 10, mathId);
                    uint32_t brId = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(jc, 0, brId, FIX_BC19, TGT_COLD, bailColdIdx);

                    inl_load(jc, b, 11, rb + 1u);
                    if ((knownNumMask & (1u << (rb + 1u))) == 0u) {
                        e_cmp64(b, 11, R_TAGBASE);
                        uint32_t brNn = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(jc, 0, brNn, FIX_BC19, TGT_COLD, bailColdIdx);
                    }
                    e_fmov_d_x(b, 0, 11);
                    if (mathId == CH_NATIVE_FAST_MATH_SQRT)       e_fsqrt(b, 0, 0);
                    else if (mathId == CH_NATIVE_FAST_MATH_ABS)   e_fabs(b, 0, 0);
                    else if (mathId == CH_NATIVE_FAST_MATH_FLOOR) e_frintm(b, 0, 0);
                    else if (mathId == CH_NATIVE_FAST_MATH_CEIL)  e_frintp(b, 0, 0);
                    else                                          e_frintz(b, 0, 0);
                    e_fcmp(b, 0, 0);
                    uint32_t brOk = e_bcond_raw(b, A64_VC, 0);
                    e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                    uint32_t brSt = e_b_raw(b, 0);
                    patch_b19_local(b, brOk, b->len);
                    e_fmov_x_d(b, 0, 0);
                    patch_b26_local(b, brSt, b->len);
                    inl_store(jc, b, 0, a);
                    INL_KILL(a); knownNumMask |= (1u << a);
                } else if (rc == 1u && jit_peek_array_proto_fast(vm, cfm, ic, CH_NATIVE_FAST_ARRAY_PUSH, &apShape, &apSlot)) {
                    /* Terminal 1-arg Array.prototype.push(x): zero-alloc, WB-guarded, atomic! */
                    inl_load(jc, b, 0, rb);
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_mov32(b, 9, 0);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x30(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_tst32_0x80(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));
                    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                    e_cmp32(b, 9, 11);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 11, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, apShape, 12);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 0, 11, (uint32_t)sizeof(ChObjectCell) + apSlot * 4u);
                    e_and32_7(b, 9, 0);
                    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 0, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 9, R_CAGE, 0, 0);
                    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 11, CH_CELL_NATIVE_FN);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 11);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr16(b, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
                    e_cmp32_imm(b, 11, CH_NATIVE_FAST_ARRAY_PUSH);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                    e_ldr32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
                    e_ldr32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 12, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 12, R_CAGE, 12, 0); /* storPtr */
                    e_ldr32(b, 9, 12, (uint32_t)offsetof(ChCellHeader, extra)); /* cap */
                    e_cmp32(b, 13, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 9, 13);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    inl_load(jc, b, 1, rb + 1u);
                    e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                    uint32_t brPushSv = e_cbnz32_raw(b, 9, 0);

                    e_cmp64(b, 1, R_TAGBASE);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_imm(b, 9, 12, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_str64_idx(b, 1, 9, 13);
                    uint32_t brPushDoneD = e_b_raw(b, 0);

                    patch_b19_local(b, brPushSv, b->len);
                    e_pack_sv_noalloc(jc, b, bailColdIdx);
                    e_ldr8(b, 11, 12, (uint32_t)offsetof(ChCellHeader, flags));
                    e_emit_wb_guard(jc, b, 12, 11, bailColdIdx);
                    e_add64_imm(b, 9, 12, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str32_idx(b, 2, 9, 13);

                    patch_b26_local(b, brPushDoneD, b->len);
                    e_add32_imm(b, 13, 13, 1);
                    e_str32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_str32(b, 13, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_ucvtf_d_w(b, 0, 13);
                    e_fmov_x_d(b, 0, 0);
                    inl_store(jc, b, 0, a);
                    INL_KILL(a); knownNumMask |= (1u << a);
                } else if (rc == 0u && jit_peek_array_proto_fast(vm, cfm, ic, CH_NATIVE_FAST_ARRAY_POP, &apShape, &apSlot)) {
                    /* Terminal 0-arg Array.prototype.pop(): zero-alloc, hole-safe, atomic! */
                    inl_load(jc, b, 0, rb);
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_mov32(b, 9, 0);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x30(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_tst32_0x80(b, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));
                    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                    e_cmp32(b, 9, 11);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 11, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, apShape, 12);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr32(b, 0, 11, (uint32_t)sizeof(ChObjectCell) + apSlot * 4u);
                    e_and32_7(b, 9, 0);
                    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 0, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 9, R_CAGE, 0, 0);
                    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 11, CH_CELL_NATIVE_FN);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 11);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_ldr16(b, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
                    e_cmp32_imm(b, 11, CH_NATIVE_FAST_ARRAY_POP);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);

                    e_ldr32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
                    e_cmp32(b, 13, R_ZR);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_LE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_sub32_imm(b, 13, 13, 1); /* idx = len - 1 */
                    e_ldr32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                    jc_add_fixup(jc, 0, e_cbz32_raw(b, 12, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_uxtw(b, 12, R_CAGE, 12, 0); /* storPtr */
                    e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                    uint32_t brPopSv = e_cbnz32_raw(b, 9, 0);

                    e_ldr32(b, 9, 12, (uint32_t)offsetof(ChDoubleArrayCell, len));
                    e_cmp32(b, 13, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_imm(b, 9, 12, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_ldr64_idx(b, 0, 9, 13);
                    e_str32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_str32(b, 13, 12, (uint32_t)offsetof(ChDoubleArrayCell, len));
                    uint32_t brPopDoneD = e_b_raw(b, 0);

                    patch_b19_local(b, brPopSv, b->len);
                    e_ldr32(b, 9, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 13, 9);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    e_add64_imm(b, 9, 12, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 0, 9, 13);
                    e_cmp32_imm(b, 0, CH_SV_EMPTY);
                    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_EQ, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                    /* Unpack BEFORE updating length so any bailout leaves array untouched! */
                    jit_inl_unpack_sv(jc, b, bailColdIdx);
                    e_str32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_str32(b, 13, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));

                    patch_b26_local(b, brPopDoneD, b->len);
                    inl_store(jc, b, 0, a);
                    INL_KILL(a);
                } else if (inlDepth == 0u) {
                    /* 1-level nested leaf method call (depth 0 -> depth 1 using sliceOff + 160u)! */
                    JitMethodCand subC[4];
                    uint32_t subN = jit_resolve_method_cands(
                        vm, cfm, jc->curFnId, calleeFnId, ic,
                        (rb < JIT_INL_MAX_REGS) ? cRegGlob[rb] : -1,
                        (rb < JIT_INL_MAX_REGS) ? cPeekValid[rb] : 0,
                        (rb < JIT_INL_MAX_REGS) ? cPeekSv[rb] : 0u, rc, subC, 0, 1u);
                    if (subN == 0u || !subC[0].isInlineLeaf) {
                        uint32_t brBail = e_b_raw(b, 0);
                        jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                        break;
                    }
                    int subIsCl = (subC[0].picKind == CH_PIC_FN_OWN_INLINE) ? 1 : 0;
                    uint32_t subFnId = subC[0].calleeFnId;
                    uint32_t subUniqueShape = subC[0].recvShapeId;
                    for (uint32_t si = 1u; si < subN; si++) {
                        if (subC[si].recvShapeId != subUniqueShape) subUniqueShape = 0u;
                    }
                    /* Save outer x14 (thisObjPtr) and x15 (calleeClOff) in sliceOff + 136 / 144 */
                    e_str64(b, 14, R_SP, sliceOff + 136u);
                    e_str64(b, 15, R_SP, sliceOff + 144u);
                    if (subIsCl) {
                        inl_load(jc, b, 1, rb);
                        e_lsr64(b, 9, 1, 48);
                        e_cmp32_val(b, 9, 0xFFFDu, 10);
                        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_mov32(b, 9, 1);
                        jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                        e_ldr32(b, 9, 10, (uint32_t)offsetof(ChClosureCell, pad));
                        jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    } else if (!isClosureRecv && (knownThisMask & (1u << rb)) != 0u) {
                        e_ldr64(b, 1, R_SP, sliceOff + 128u);
                        e_mov64(b, 10, 14);
                        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    } else {
                        inl_load(jc, b, 1, rb);
                        e_lsr64(b, 9, 1, 48);
                        e_cmp32_val(b, 9, 0xFFFEu, 10);
                        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_mov32(b, 9, 1);
                        jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_add64_uxtw(b, 10, R_CAGE, 9, 0);
                        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                        jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, bailColdIdx);
                        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    }
                    uint32_t subHits[4];
                    for (uint32_t si = 0; si < subN; si++) {
                        subHits[si] = jit_emit_cand_guard_and_jump(b, &subC[si], 1);
                    }
                    uint32_t brSubMiss = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brSubMiss, FIX_B26, TGT_COLD, bailColdIdx);
                    for (uint32_t si = 0; si < subN; si++) patch_b26_local(b, subHits[si], b->len);
                    if (subIsCl) e_mov64(b, 14, R_ZR);
                    else e_mov64(b, 14, 10);
                    uint32_t subDoneBrs[32]; uint32_t subDoneCnt = 0;
                    jit_emit_inlined_leaf(
                        jc, b, vm, &vm->funcs[subFnId], subFnId,
                        a, rb, rc, subIsCl ? 0u : subUniqueShape, subIsCl, bailColdIdx,
                        sliceOff + 160u, 1, sliceOff, 1, sliceOff, 1u, 0, 0u, 0,
                        subDoneBrs, &subDoneCnt);
                    for (uint32_t di = 0; di < subDoneCnt; di++) patch_b26_local(b, subDoneBrs[di], b->len);
                    e_ldr64(b, 14, R_SP, sliceOff + 136u);
                    e_ldr64(b, 15, R_SP, sliceOff + 144u);
                    inlObjReg = -1; inlObjShape = 0u;
                    INL_KILL(a);
                } else {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                }
                break;
            }
            case CH_OP_THROW: {
                uint32_t brBail = e_b_raw(b, 0);
                jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                INL_CLEAR_BB();
                break;
            }
            case CH_OP_RET: {
                if (isCtor) {
                    if (ctorReturnThisOnly) {
                        e_ldr64(b, 0, R_SP, sliceOff + 128u);
                    } else {
                        inl_load(jc, b, 0, a);
                        e_lsr64(b, 9, 0, 48);
                        e_cmp32_val(b, 9, 0xFFFEu, 10);
                        uint32_t brIsObj = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp32_val(b, 9, 0xFFFDu, 10);
                        uint32_t brIsCl = e_bcond_raw(b, A64_EQ, 0);
                        e_ldr64(b, 0, R_SP, sliceOff + 128u);
                        uint32_t keepRet = b->len;
                        patch_b19_local(b, brIsObj, keepRet);
                        patch_b19_local(b, brIsCl, keepRet);
                    }
                } else {
                    inl_load(jc, b, 0, a);
                }
                if (dstInInline) inl_store_off(b, 0, dstSliceOff, dstReg);
                else e_store_reg(b, 0, dstReg);
                if (*outDoneCnt < 32u) outDoneBrs[(*outDoneCnt)++] = e_b_raw(b, 0);
                else jc->fail = 1;
                INL_CLEAR_BB();
                break;
            }
            default: {
                uint32_t brBail = e_b_raw(b, 0);
                jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailColdIdx);
                break;
            }
        }
        p += jit_insn_words(w);
    }

    for (uint32_t i = 0; i < inlBrCnt; i++) {
        uint32_t dstOff = inlPcOff[inlBrs[i].dstPc];
        if (inlBrs[i].kind == FIX_B26) patch_b26_local(b, inlBrs[i].srcIdx, dstOff);
        else patch_b19_local(b, inlBrs[i].srcIdx, dstOff);
    }
    #undef INL_KILL
    #undef INL_CLEAR_BB
    #undef inl_load
    #undef inl_store
}

/* Super-compact baked direct JIT-to-JIT call for warmed non-leaf callees!
 * Inputs: x1 = thisVal, w15 = calleeClOff. Preserves exact ChCallFrame & fuel semantics. */
static void jit_emit_baked_direct_call(
    JitCtx *jc, JitBuf *b, const ChFuncMeta *cfm, uint32_t calleeFnId,
    uint32_t dst, uint32_t argBase, uint32_t argc, uint32_t coldIdx, int isSelfRecursive
) {
    /* 1. Depth + frame + register-stack bounds */
    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_cmp32_imm(b, 14, CH_AOT_MAX_DEPTH);
    uint32_t brDep = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brDep, FIX_BC19, TGT_COLD, coldIdx);

    e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
    e_add64_reg(b, 12, R_FP, 12); /* x12 = nxt */
    e_ldr64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
    e_cmp64(b, 12, 9);
    uint32_t brFr = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brFr, FIX_BC19, TGT_COLD, coldIdx);

    uint32_t callerRegBytes = jc->numRegs * 8u;
    if (callerRegBytes <= 0xFFFu) e_add64_imm(b, 13, R_REGS, callerRegBytes);
    else { e_imm32(b, 13, callerRegBytes); e_add64_reg(b, 13, R_REGS, 13); }
    uint32_t calleeRegBytes = (uint32_t)cfm->numRegs * 8u;
    if (calleeRegBytes <= 0xFFFu) e_add64_imm(b, 9, 13, calleeRegBytes);
    else { e_imm32(b, 9, calleeRegBytes); e_add64_reg(b, 9, 13, 9); }
    e_ldr64(b, 10, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
    e_cmp64(b, 9, 10);
    uint32_t brRg = e_bcond_raw(b, A64_HI, 0);
    jc_add_fixup(jc, 0, brRg, FIX_BC19, TGT_COLD, coldIdx);

    /* 2. Copy args & unroll/fill UNDEFINED for remaining callee regs */
    uint32_t nCopy = (argc < cfm->numRegs) ? argc : (uint32_t)cfm->numRegs;
    for (uint32_t k = 0; k < nCopy; k++) {
        e_load_reg(b, 9, argBase + k);
        e_str64(b, 9, 13, k * 8u);
    }
    uint32_t rem = (cfm->numRegs > nCopy) ? ((uint32_t)cfm->numRegs - nCopy) : 0u;
    if (rem <= 16u) {
        uint32_t k = nCopy;
        for (; k + 1u < cfm->numRegs && (k * 8u) <= 504u; k += 2u) {
            e_stp_off(b, R_UNDEF, R_UNDEF, 13, (int32_t)(k * 8u));
        }
        for (; k < cfm->numRegs; k++) {
            e_str64(b, R_UNDEF, 13, k * 8u);
        }
    } else {
        e_imm32(b, 9, nCopy);
        e_imm32(b, 10, cfm->numRegs);
        uint32_t fillLoop = b->len;
        e_str64_idx(b, R_UNDEF, 13, 9);
        e_add32_imm(b, 9, 9, 1);
        e_cmp32(b, 9, 10);
        e_bcond_raw(b, A64_LO, (int32_t)fillLoop - (int32_t)b->len);
    }

    /* 3. Populate nxt frame with baked fnId + argc */
    e_str64(b, 13, 12, (uint32_t)offsetof(ChCallFrame, regs));
    uint32_t argByteOff = argBase * 8u;
    if (argByteOff <= 0xFFFu) e_add64_imm(b, 9, R_REGS, argByteOff);
    else { e_imm32(b, 9, argByteOff); e_add64_reg(b, 9, R_REGS, 9); }
    e_str64(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argPtr));
    e_imm32(b, 9, calleeFnId);
    e_str32(b, 9, 12, (uint32_t)offsetof(ChCallFrame, fnId));
    e_str32(b, 15, 12, (uint32_t)offsetof(ChCallFrame, closure));
    e_str64(b, 1, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
    e_str64(b, R_UNDEF, 12, (uint32_t)offsetof(ChCallFrame, newTarget));
    e_imm32(b, 9, argc);
    e_str16(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argc));
    e_str8(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, tryDepth));
    e_str32(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, pad));
    e_str64(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, savedIp)); /* no interpreter ip (JSVM.framePc) */

    e_str64(b, 12, R_VM, (uint32_t)offsetof(ChVmState, fp));
    e_add32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

    e_mov64(b, 0, 12);
    e_mov64(b, 1, 13);
    if (isSelfRecursive) {
        e_bl_raw(b, (int32_t)CH_JIT_FAST_ENTRY_WORDS - (int32_t)b->len);
    } else {
        uintptr_t fastEntryAddr = (uintptr_t)cfm->aotFn + CH_JIT_FAST_ENTRY_BYTES;
        e_imm64(b, 16, (uint64_t)fastEntryAddr);
        e_blr(b, 16);
    }

    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_sub32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

    e_check_status_cold(jc, b, 0);
    e_store_reg(b, 1, dst);
}

/* Helper to emit proto-chain shape verification + closure fnId guard for one JitMethodCand.
 * On entry: x10 = receiver ChObjectCell* (or ownProps ChObjectCell* for FN_OWN_INLINE).
 * On match: sets w15 = calleeClOff and branches (B26) to *outHitBr; on mismatch falls through to next! */
static uint32_t jit_emit_cand_guard_and_jump(
    JitBuf *b, const JitMethodCand *c, int checkRecvShape
) {
    uint32_t failBrs[24];
    uint32_t failCnt = 0;
    if (checkRecvShape) {
        e_cmp32_val(b, 11, c->recvShapeId, 9);
        failBrs[failCnt++] = e_bcond_raw(b, A64_NE, 0);
    }
    if (c->hops == 0u) {
        if (c->picKind == CH_PIC_FN_OWN_INLINE) {
            /* CH_PIC_FN_OWN_INLINE slot can be inline (< header.aux) or in overflow (slot - header.aux) */
            e_ldr16(b, 12, 10, (uint32_t)offsetof(ChCellHeader, aux));
            e_imm32(b, 9, (uint32_t)c->slotIdx);
            e_cmp32(b, 9, 12);
            uint32_t brOvf = e_bcond_raw(b, A64_HS, 0);
            e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + (uint32_t)c->slotIdx * 4u);
            uint32_t brLoaded = e_b_raw(b, 0);
            patch_b19_local(b, brOvf, b->len);
            e_sub64_reg(b, 9, 9, 12);
            e_ldr32(b, 12, 10, (uint32_t)offsetof(ChObjectCell, overflow));
            failBrs[failCnt++] = e_cbz32_raw(b, 12, 0);
            e_add64_uxtw(b, 12, R_CAGE, 12, 0);
            e_ldr32(b, 13, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
            e_cmp32(b, 9, 13);
            failBrs[failCnt++] = e_bcond_raw(b, A64_HS, 0);
            e_add64_imm(b, 12, 12, (uint32_t)sizeof(ChSmallValueArrayCell));
            e_ldr32_idx(b, 0, 12, 9);
            patch_b26_local(b, brLoaded, b->len);
        } else if (c->picKind == CH_PIC_OWN_OVERFLOW) {
            e_ldr32(b, 12, 10, (uint32_t)offsetof(ChObjectCell, overflow));
            failBrs[failCnt++] = e_cbz32_raw(b, 12, 0);
            e_add64_uxtw(b, 12, R_CAGE, 12, 0);
            e_ldr32(b, 13, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
            e_cmp32_val(b, 13, (uint32_t)c->slotIdx, 9);
            failBrs[failCnt++] = e_bcond_raw(b, A64_LS, 0);
            e_ldr32(b, 0, 12, (uint32_t)sizeof(ChSmallValueArrayCell) + (uint32_t)c->slotIdx * 4u);
        } else {
            e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + (uint32_t)c->slotIdx * 4u);
        }
    } else {
        e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
        for (uint32_t h = 0; h < c->hops; h++) {
            failBrs[failCnt++] = e_cbz32_raw(b, 9, 0);
            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
            e_ldr8(b, 12, 9, (uint32_t)offsetof(ChCellHeader, kind));
            e_cmp32_imm(b, 12, CH_CELL_OBJECT);
            failBrs[failCnt++] = e_bcond_raw(b, A64_NE, 0);
            e_ldr32(b, 12, 9, (uint32_t)offsetof(ChCellHeader, extra));
            e_cmp32_val(b, 12, c->protoShapes[h], 13);
            failBrs[failCnt++] = e_bcond_raw(b, A64_NE, 0);
            if (h + 1u < c->hops) {
                e_ldr32(b, 9, 9, (uint32_t)offsetof(ChObjectCell, proto));
            }
        }
        if (c->picKind == CH_PIC_PROTO_OVERFLOW) {
            e_ldr32(b, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
            failBrs[failCnt++] = e_cbz32_raw(b, 9, 0);
            e_add64_uxtw(b, 9, R_CAGE, 9, 0);
            e_ldr32(b, 12, 9, (uint32_t)offsetof(ChSmallValueArrayCell, len));
            e_cmp32_val(b, 12, (uint32_t)c->slotIdx, 13);
            failBrs[failCnt++] = e_bcond_raw(b, A64_LS, 0);
            e_ldr32(b, 0, 9, (uint32_t)sizeof(ChSmallValueArrayCell) + (uint32_t)c->slotIdx * 4u);
        } else {
            e_ldr32(b, 0, 9, (uint32_t)sizeof(ChObjectCell) + (uint32_t)c->slotIdx * 4u);
        }
    }
    e_and32_7(b, 9, 0);
    e_cmp32_imm(b, 9, CH_STAG_CLOSURE);
    failBrs[failCnt++] = e_bcond_raw(b, A64_NE, 0);
    e_and32_not7(b, 15, 0);
    failBrs[failCnt++] = e_cbz32_raw(b, 15, 0);
    e_add64_uxtw(b, 9, R_CAGE, 15, 0);
    e_ldr32(b, 12, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32_val(b, 12, c->calleeFnId, 13);
    failBrs[failCnt++] = e_bcond_raw(b, A64_NE, 0);
    uint32_t brHit = e_b_raw(b, 0);
    for (uint32_t f = 0; f < failCnt; f++) patch_b19_local(b, failBrs[f], b->len);
    return brHit;
}

static void jit_emit_call_method_pic(
    JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t recvReg, uint32_t argc,
    uint32_t atomId, uint32_t icIdx, int32_t recvGlobalIc,
    int hasPeekRecv, uint32_t peekRecvSv, int useBbObj, int dstIsDead,
    const ChFuncMeta *fm, ChVmState *vm
) {
    uint32_t coldIdx = jc->coldB.len;
    e_sub64_imm(&jc->coldB, R_SP, R_SP, 16);
    e_add64_imm(&jc->coldB, 9, R_SP, jc->scratch0Off + 16u);
    e_str64(&jc->coldB, 9, R_SP, 0);
    e_mov64(&jc->coldB, 0, R_VM);
    e_mov64(&jc->coldB, 1, R_FP);
    e_imm32(&jc->coldB, 2, jc->numRegs);
    e_load_reg(&jc->coldB, 3, recvReg);
    e_imm32(&jc->coldB, 4, atomId | (dstIsDead ? 0x80000000u : 0u));
    e_imm64(&jc->coldB, 5, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
    uint32_t argByteOff = (recvReg + 1u) * 8u;
    if (argByteOff <= 0xFFFu) {
        e_add64_imm(&jc->coldB, 6, R_REGS, argByteOff);
    } else {
        e_imm32(&jc->coldB, 6, argByteOff);
        e_add64_reg(&jc->coldB, 6, R_REGS, 6);
    }
    e_imm32(&jc->coldB, 7, argc);
    e_call_helper(&jc->coldB, (uint32_t)offsetof(ChJitHelpers, callMethod));
    e_add64_imm(&jc->coldB, R_SP, R_SP, 16);
    e_check_status_cold(jc, &jc->coldB, 1);
    e_ldr64(&jc->coldB, 0, R_SP, jc->scratch0Off);
    e_store_reg(&jc->coldB, 0, dst);
    uint32_t brBack = e_b_raw(&jc->coldB, 0);

    if (fm->ics == NULL || icIdx >= fm->numIcs) {
        uint32_t brCold = e_b_raw(b, 0);
        jc_add_fixup(jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
        jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
        return;
    }

    /* Resolve speculative inline-leaf & baked-direct-call candidates from live ChPic4 feedback */
    JitMethodCand cands[4];
    uint32_t candCnt = jit_resolve_method_cands(vm, fm, jc->curFnId, jc->curFnId, icIdx, recvGlobalIc, hasPeekRecv, peekRecvSv, argc, cands, 1, 0u);

    /* Separate closure-receiver (CH_PIC_FN_OWN_INLINE, e.g. Strength.stronger) vs object-receiver cands */
    int hasClCand = 0;
    JitMethodCand clCand;
    memset(&clCand, 0, sizeof(clCand));
    JitMethodCand objCands[4];
    uint32_t objCandCnt = 0;
    for (uint32_t i = 0; i < candCnt; i++) {
        if (cands[i].picKind == CH_PIC_FN_OWN_INLINE) {
            if (!hasClCand) { clCand = cands[i]; hasClCand = 1; }
        } else {
            objCands[objCandCnt++] = cands[i];
        }
    }

    /* x1 = thisVal (preserved all the way into e_emit_direct_call!) */
    uint32_t arrPushCold = 0, arrPushBack = 0;
    uint32_t arrPopCold = 0, arrPopBack = 0;
    uint32_t nativeMathCold = 0, nativeMathBack = 0;
    uint32_t nativeMath2Cold = 0, nativeMath2Back = 0;
    uint32_t strCharCodeCold = 0, strCharCodeBack = 0;
    uint32_t strReplaceCold = 0, strReplaceBack = 0;
    if (argc == 0u) {
        /* Cold inline 0-arg Array.prototype.pop() fast path for CH_CELL_ARRAY (zero mainB bloat!) */
        JitBuf *cb = &jc->coldB;
        arrPopCold = cb->len;
        e_cmp32_imm(cb, 9, CH_CELL_ARRAY);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x30(cb, 9);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_tst32_0x80(cb, 9);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
        e_imm64(cb, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
        e_ldr32(cb, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
        e_lsr32(cb, 9, 13, 8);
        e_cmp32(cb, 9, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_and32_ff(cb, 13, 13);
        e_cmp32_imm(cb, 13, CH_PIC_ARRAY_PROTO_INLINE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 14, (uint32_t)offsetof(ChPicEntry, aux));
        e_cmp32(cb, 9, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
        e_ldr32(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, extra));
        e_ldr32(cb, 12, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
        e_cmp32(cb, 11, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32(cb, 15, 11);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 9, 9, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(cb, 0, 9, 15);
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 11, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32_imm(cb, 11, CH_NATIVE_FAST_ARRAY_POP);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);

        e_ldr32(cb, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
        e_cmp32(cb, 13, R_ZR);
        e_bcond_raw(cb, A64_LE, (int32_t)coldIdx - (int32_t)cb->len);
        e_sub32_imm(cb, 13, 13, 1); /* idx = len - 1 */
        e_ldr32(cb, 14, 10, (uint32_t)offsetof(ChArrayCell, storage));
        e_cbz32_raw(cb, 14, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 14, R_CAGE, 14, 0); /* storPtr */
        e_ldr16(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
        uint32_t brPopSv = e_cbnz32_raw(cb, 9, 0);

        e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChDoubleArrayCell, len));
        e_cmp32(cb, 13, 9);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChDoubleArrayCell));
        e_ldr64_idx(cb, 0, 15, 13);
        uint32_t brPopDoneD = e_b_raw(cb, 0);

        patch_b19_local(cb, brPopSv, cb->len);
        e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
        e_cmp32(cb, 13, 9);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChSmallValueArrayCell));
        e_ldr32_idx(cb, 0, 15, 13);
        e_cmp32_imm(cb, 0, CH_SV_EMPTY);
        e_bcond_raw(cb, A64_EQ, (int32_t)coldIdx - (int32_t)cb->len);
        /* Inline SV unpack directly in coldB BEFORE updating len so any unknown tag bails atomically! */
        e_and32_7(cb, 9, 0);
        uint32_t brPN0 = e_cbnz32_raw(cb, 9, 0);
        e_mov32(cb, 0, 0); e_movk64(cb, 0, 0xFFFEu, 3);
        uint32_t brPUnp0 = e_b_raw(cb, 0);
        patch_b19_local(cb, brPN0, cb->len);
        e_cmp32_imm(cb, 9, CH_STAG_SMI);
        uint32_t brPN1 = e_bcond_raw(cb, A64_NE, 0);
        e_asr32(cb, 0, 0, 3); e_scvtf_d_w(cb, 0, 0); e_fmov_x_d(cb, 0, 0);
        uint32_t brPUnp1 = e_b_raw(cb, 0);
        patch_b19_local(cb, brPN1, cb->len);
        e_cmp32_imm(cb, 9, CH_STAG_BOXED_DOUBLE);
        uint32_t brPN2 = e_bcond_raw(cb, A64_NE, 0);
        e_and32_not7(cb, 9, 0); e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
        e_ldr64(cb, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        uint32_t brPUnp2 = e_b_raw(cb, 0);
        patch_b19_local(cb, brPN2, cb->len);
        e_cmp32_imm(cb, 9, CH_STAG_STRING);
        uint32_t brPN3 = e_bcond_raw(cb, A64_NE, 0);
        e_and32_not7(cb, 0, 0); e_movk64(cb, 0, 0xFFFCu, 3);
        uint32_t brPUnp3 = e_b_raw(cb, 0);
        patch_b19_local(cb, brPN3, cb->len);
        e_cmp32_imm(cb, 9, CH_STAG_CLOSURE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_and32_not7(cb, 0, 0); e_movk64(cb, 0, 0xFFFDu, 3);

        uint32_t popStoreLen = cb->len;
        patch_b26_local(cb, brPopDoneD, popStoreLen);
        patch_b26_local(cb, brPUnp0, popStoreLen);
        patch_b26_local(cb, brPUnp1, popStoreLen);
        patch_b26_local(cb, brPUnp2, popStoreLen);
        patch_b26_local(cb, brPUnp3, popStoreLen);
        e_str32(cb, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
        e_str32(cb, 13, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
        e_store_reg(cb, 0, dst);
        arrPopBack = e_b_raw(cb, 0);
    }
    if (argc == 1u) {
        /* Cold inline Array.prototype.push(x) fast path for CH_CELL_ARRAY (zero mainB bloat!) */
        JitBuf *cb = &jc->coldB;
        arrPushCold = cb->len;
        e_cmp32_imm(cb, 9, CH_CELL_ARRAY);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x30(cb, 9);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_tst32_0x80(cb, 9);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
        e_imm64(cb, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
        e_ldr32(cb, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
        e_lsr32(cb, 9, 13, 8);
        e_cmp32(cb, 9, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_and32_ff(cb, 13, 13);
        e_cmp32_imm(cb, 13, CH_PIC_ARRAY_PROTO_INLINE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 14, (uint32_t)offsetof(ChPicEntry, aux));
        e_cmp32(cb, 9, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
        e_ldr32(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, extra));
        e_ldr32(cb, 12, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
        e_cmp32(cb, 11, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32(cb, 15, 11);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 9, 9, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(cb, 0, 9, 15);
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len); /* CH_STAG_OBJECT == 0 */
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 11, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 11); /* CH_FLAG_JSI_HOST_FN */
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32_imm(cb, 11, CH_NATIVE_FAST_ARRAY_PUSH);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);

        /* Verified arr.push(val): check len < cap, stor.len == len */
        e_ldr32(cb, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
        e_ldr32(cb, 14, 10, (uint32_t)offsetof(ChArrayCell, storage));
        e_cbz32_raw(cb, 14, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 14, R_CAGE, 14, 0); /* storPtr */
        e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChCellHeader, extra)); /* cap */
        e_cmp32(cb, 13, 9);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
        e_cmp32(cb, 9, 13);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_load_reg(cb, 1, recvReg + 1u); /* x1 = val */
        e_ldr16(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
        uint32_t brPushSv = e_cbnz32_raw(cb, 9, 0);

        /* PACKED_DOUBLE push */
        e_cmp64(cb, 1, R_TAGBASE);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChDoubleArrayCell));
        e_str64_idx(cb, 1, 15, 13);
        uint32_t brPushBump1 = e_b_raw(cb, 0);

        /* PACKED_SV push (SMI or OBJECT without needing WB) */
        patch_b19_local(cb, brPushSv, cb->len);
        e_cmp64(cb, 1, R_TAGBASE);
        uint32_t brPushNotNum = e_bcond_raw(cb, A64_HS, 0);
        e_fmov_d_x(cb, 0, 1);
        e_fjcvtzs(cb, 2, 0);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_lsl32(cb, 9, 2, 3);
        e_asr32(cb, 9, 9, 3);
        e_cmp32(cb, 9, 2);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_lsl32(cb, 2, 2, 3);
        e_orr32_3(cb, 2, 2);
        uint32_t brPushStoreSv = e_b_raw(cb, 0);

        patch_b19_local(cb, brPushNotNum, cb->len);
        e_lsr64(cb, 9, 1, 48);
        e_cmp32_val(cb, 9, 0xFFFEu, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_mov32(cb, 2, 1); /* CH_STAG_OBJECT == 0 */
        e_cbz32_raw(cb, 2, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 12, 14, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x08(cb, 12); /* CH_FLAG_OLD_GEN */
        uint32_t brPushNurs = e_bcond_raw(cb, A64_EQ, 0);
        e_tst32_0x04(cb, 12); /* CH_FLAG_REMEMBERED */
        uint32_t brPushRem = e_bcond_raw(cb, A64_NE, 0);
        e_ldr32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, barrierLimit));
        e_cmp32(cb, 2, 9);
        e_bcond_raw(cb, A64_LO, (int32_t)coldIdx - (int32_t)cb->len);
        patch_b19_local(cb, brPushNurs, cb->len);
        patch_b19_local(cb, brPushRem, cb->len);

        patch_b26_local(cb, brPushStoreSv, cb->len);
        e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChSmallValueArrayCell));
        e_str32_idx(cb, 2, 15, 13);

        patch_b26_local(cb, brPushBump1, cb->len);
        e_add32_imm(cb, 13, 13, 1);
        e_str32(cb, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
        e_str32(cb, 13, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
        e_ucvtf_d_w(cb, 0, 13);
        e_fmov_x_d(cb, 0, 0);
        e_store_reg(cb, 0, dst);
        arrPushBack = e_b_raw(cb, 0);

        /* Cold inline Math.sqrt / abs / floor / ceil / trunc (1-arg CH_CELL_NATIVE_FN) */
        nativeMathCold = cb->len;
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len); /* CH_STAG_OBJECT == 0 */
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 10, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 10); /* CH_FLAG_JSI_HOST_FN */
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, aux));
        /* Direct RegExp.prototype.exec / test fast path (avoids re-running PIC lookup in jit_h_call_method) */
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_REGEXP_EXEC);
        uint32_t brNotReExec = e_bcond_raw(cb, A64_NE, 0);
        e_mov64(cb, 2, 1); /* thisVal */
        e_mov64(cb, 0, R_VM);
        e_mov64(cb, 1, R_FP);
        e_load_reg(cb, 3, recvReg + 1u);
        e_imm32(cb, 4, dstIsDead ? 1u : 0u);
        e_add64_imm(cb, 5, R_SP, jc->scratch0Off);
        e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, regexpExec));
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr64(cb, 0, R_SP, jc->scratch0Off);
        uint32_t brReExecDone = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotReExec, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_REGEXP_TEST);
        uint32_t brNotReTest = e_bcond_raw(cb, A64_NE, 0);
        /* x1 already holds thisVal */
        e_mov64(cb, 0, R_VM);
        e_load_reg(cb, 2, recvReg + 1u);
        e_add64_imm(cb, 3, R_SP, jc->scratch0Off);
        e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, regexpTest));
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr64(cb, 0, R_SP, jc->scratch0Off);
        uint32_t brReTestDone = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotReTest, cb->len);
        e_load_reg(cb, 11, recvReg + 1u);
        e_cmp64(cb, 11, R_TAGBASE);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_fmov_d_x(cb, 0, 11);

        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_SQRT);
        uint32_t brNotSqrt = e_bcond_raw(cb, A64_NE, 0);
        e_fsqrt(cb, 0, 0);
        uint32_t brMath1 = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotSqrt, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_ABS);
        uint32_t brNotAbs = e_bcond_raw(cb, A64_NE, 0);
        e_fabs(cb, 0, 0);
        uint32_t brMath2 = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotAbs, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_FLOOR);
        uint32_t brNotFloor = e_bcond_raw(cb, A64_NE, 0);
        e_frintm(cb, 0, 0);
        uint32_t brMath3 = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotFloor, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_CEIL);
        uint32_t brNotCeil = e_bcond_raw(cb, A64_NE, 0);
        e_frintp(cb, 0, 0);
        uint32_t brMath4 = e_b_raw(cb, 0);

        patch_b19_local(cb, brNotCeil, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_TRUNC);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_frintz(cb, 0, 0);

        uint32_t mathDone = cb->len;
        patch_b26_local(cb, brMath1, mathDone);
        patch_b26_local(cb, brMath2, mathDone);
        patch_b26_local(cb, brMath3, mathDone);
        patch_b26_local(cb, brMath4, mathDone);
        e_fcmp(cb, 0, 0);
        uint32_t brMathOk = e_bcond_raw(cb, A64_VC, 0);
        e_imm64(cb, 0, CH_CANONICAL_NAN_BITS);
        uint32_t brMathStore = e_b_raw(cb, 0);
        patch_b19_local(cb, brMathOk, cb->len);
        e_fmov_x_d(cb, 0, 0);
        uint32_t nativeStoreBlk = cb->len;
        patch_b26_local(cb, brReExecDone, nativeStoreBlk);
        patch_b26_local(cb, brReTestDone, nativeStoreBlk);
        patch_b26_local(cb, brMathStore, nativeStoreBlk);
        e_store_reg(cb, 0, dst);
        nativeMathBack = e_b_raw(cb, 0);

        /* Cold inline String.prototype.charCodeAt(i) on ASCII inline/external strings (zero mainB bloat!) */
        strCharCodeCold = cb->len;
        e_cmp32_val(cb, 9, 0xFFFCu, 10); /* CH_PTAG_STRING */
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_mov32(cb, 10, 1);
        e_cbz32_raw(cb, 10, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
        e_imm64(cb, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
        e_ldr32(cb, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
        e_lsr32(cb, 9, 13, 8);
        e_cmp32(cb, 9, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_and32_ff(cb, 13, 13);
        e_cmp32_imm(cb, 13, CH_PIC_STRING_PROTO_INLINE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, stringProto));
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 14, (uint32_t)offsetof(ChPicEntry, aux));
        e_cmp32(cb, 9, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
        e_ldr32(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, extra));
        e_ldr32(cb, 12, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
        e_cmp32(cb, 11, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32(cb, 15, 11);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 9, 9, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(cb, 0, 9, 15);
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 11, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32_imm(cb, 11, CH_NATIVE_FAST_STR_CHAR_CODE_AT);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);

        /* Verified ASCII string + exact int index < byteLen */
        e_add64_uxtw(cb, 10, R_CAGE, 10, 0); /* x10 = strPtr */
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 9); /* CH_FLAG_ASCII */
        e_bcond_raw(cb, A64_EQ, (int32_t)coldIdx - (int32_t)cb->len);
        e_load_reg(cb, 11, recvReg + 1u);
        e_cmp64(cb, 11, R_TAGBASE);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_fmov_d_x(cb, 0, 11);
        e_fjcvtzs(cb, 11, 0);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 12, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* byteLen */
        e_cmp32(cb, 11, 12);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 9, CH_CELL_STRING_INLINE);
        uint32_t brStrNotInl = e_bcond_raw(cb, A64_NE, 0);
        e_add64_imm(cb, 10, 10, (uint32_t)sizeof(ChStringInlineCell));
        uint32_t brStrHavePtr = e_b_raw(cb, 0);
        patch_b19_local(cb, brStrNotInl, cb->len);
        e_cmp32_imm(cb, 9, CH_CELL_STRING_EXT);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr64(cb, 10, 10, (uint32_t)offsetof(ChStringExternalCell, ptr));
        e_cbz64_raw(cb, 10, (int32_t)coldIdx - (int32_t)cb->len);
        patch_b26_local(cb, brStrHavePtr, cb->len);
        e_ldr8_idx(cb, 0, 10, 11);
        e_ucvtf_d_w(cb, 0, 0);
        e_fmov_x_d(cb, 0, 0);
        e_store_reg(cb, 0, dst);
        strCharCodeBack = e_b_raw(cb, 0);
    } else if (argc == 2u) {
        /* Cold inline 2-arg Math.min(a, b) / Math.max(a, b) (exact IEEE-754 signed-zero & NaN!) */
        JitBuf *cb = &jc->coldB;
        nativeMath2Cold = cb->len;
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 10, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 10);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 10, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_load_reg(cb, 11, recvReg + 1u);
        e_cmp64(cb, 11, R_TAGBASE);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_load_reg(cb, 12, recvReg + 2u);
        e_cmp64(cb, 12, R_TAGBASE);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_fmov_d_x(cb, 0, 11);
        e_fmov_d_x(cb, 1, 12);
        /* Bail on NaN so canonical NaN is always returned cleanly */
        e_fcmp(cb, 0, 1);
        e_bcond_raw(cb, A64_VS, (int32_t)coldIdx - (int32_t)cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_MIN);
        uint32_t brNotMin = e_bcond_raw(cb, A64_NE, 0);
        e_fmin(cb, 0, 0, 1);
        uint32_t brM2Done = e_b_raw(cb, 0);
        patch_b19_local(cb, brNotMin, cb->len);
        e_cmp32_imm(cb, 10, CH_NATIVE_FAST_MATH_MAX);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_fmax(cb, 0, 0, 1);
        patch_b26_local(cb, brM2Done, cb->len);
        e_fmov_x_d(cb, 0, 0);
        e_store_reg(cb, 0, dst);
        nativeMath2Back = e_b_raw(cb, 0);

        /* Cold inline String.prototype.replace(pat, rep) fast path (zero mainB bloat!) */
        strReplaceCold = cb->len;
        e_cmp32_val(cb, 9, 0xFFFCu, 10); /* CH_PTAG_STRING */
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_mov32(cb, 10, 1);
        e_cbz32_raw(cb, 10, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
        e_imm64(cb, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
        e_ldr32(cb, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
        e_lsr32(cb, 9, 13, 8);
        e_cmp32(cb, 9, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_and32_ff(cb, 13, 13);
        e_cmp32_imm(cb, 13, CH_PIC_STRING_PROTO_INLINE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, stringProto));
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 11, 14, (uint32_t)offsetof(ChPicEntry, aux));
        e_cmp32(cb, 9, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 9, 0);
        e_ldr32(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, extra));
        e_ldr32(cb, 12, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
        e_cmp32(cb, 11, 12);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr32(cb, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32(cb, 15, 11);
        e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_imm(cb, 9, 9, (uint32_t)sizeof(ChObjectCell));
        e_ldr32_idx(cb, 0, 9, 15);
        e_and32_7(cb, 9, 0);
        e_cbnz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 9, R_CAGE, 0, 0);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 11, CH_CELL_NATIVE_FN);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr8(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(cb, 11);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr16(cb, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
        e_cmp32_imm(cb, 11, CH_NATIVE_FAST_STR_REPLACE);
        e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);

        e_mov64(cb, 2, 1); /* thisVal */
        e_mov64(cb, 0, R_VM);
        e_mov64(cb, 1, R_FP);
        e_load_reg(cb, 3, recvReg + 1u);
        e_load_reg(cb, 4, recvReg + 2u);
        e_imm32(cb, 5, dstIsDead ? 1u : 0u);
        e_add64_imm(cb, 6, R_SP, jc->scratch0Off);
        e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, strReplace));
        e_cbz32_raw(cb, 0, (int32_t)coldIdx - (int32_t)cb->len);
        e_ldr64(cb, 0, R_SP, jc->scratch0Off);
        e_store_reg(cb, 0, dst);
        strReplaceBack = e_b_raw(cb, 0);
    }

    uint32_t doneAllBrs[64];
    uint32_t doneAllCnt = 0;

    /* Fast path for static closure methods (0xFFFD, CH_PIC_FN_OWN_INLINE, e.g. Strength.stronger(s1, s2)!) */
    if (hasClCand) {
        e_load_reg(b, 1, recvReg);
        e_lsr64(b, 9, 1, 48);
        e_cmp32_val(b, 9, 0xFFFDu, 10);
        uint32_t brNotClRecv = e_bcond_raw(b, A64_NE, 0);
        e_mov32(b, 9, 1);
        uint32_t brClZ = e_cbz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brClZ, FIX_BC19, TGT_COLD, coldIdx);
        e_add64_uxtw(b, 10, R_CAGE, 9, 0);
        e_ldr32(b, 9, 10, (uint32_t)offsetof(ChClosureCell, pad));
        uint32_t brNoPad = e_cbz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brNoPad, FIX_BC19, TGT_COLD, coldIdx);
        e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = ownProps ChObjectCell* */
        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
        uint32_t brPadK = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brPadK, FIX_BC19, TGT_COLD, coldIdx);
        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
        if (clCand.isInlineLeaf && jc->hasInlineLeaf && (!clCand.hasNested || jc->hasNestedInlineLeaf)) {
            e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
            uint32_t brFuel = e_cbnz32_raw(b, 9, 0);
            jc_add_fixup(jc, 0, brFuel, FIX_BC19, TGT_COLD, coldIdx);
            uint32_t brClHit = jit_emit_cand_guard_and_jump(b, &clCand, 1);
            uint32_t brClMiss = e_b_raw(b, 0);
            jc_add_fixup(jc, 0, brClMiss, FIX_B26, TGT_COLD, coldIdx);
            patch_b26_local(b, brClHit, b->len);
            e_mov64(b, 14, R_ZR);
            jit_emit_inlined_leaf(jc, b, vm, &vm->funcs[clCand.calleeFnId], clCand.calleeFnId,
                                  dst, recvReg, argc, 0u, 1, coldIdx,
                                  jc->inlineBaseOff, 0, 0u, 0, 0u, 0u, 0, 0u, 0, doneAllBrs, &doneAllCnt);
        } else if (clCand.isDirectJit) {
            uint32_t brClHit = jit_emit_cand_guard_and_jump(b, &clCand, 1);
            uint32_t brClMiss = e_b_raw(b, 0);
            jc_add_fixup(jc, 0, brClMiss, FIX_B26, TGT_COLD, coldIdx);
            patch_b26_local(b, brClHit, b->len);
            jit_emit_baked_direct_call(jc, b, &vm->funcs[clCand.calleeFnId], clCand.calleeFnId,
                                       dst, recvReg + 1u, argc, coldIdx, 0);
            if (doneAllCnt < 64u) doneAllBrs[doneAllCnt++] = e_b_raw(b, 0);
        }
        patch_b19_local(b, brNotClRecv, b->len);
    }

    if (useBbObj && !hasClCand) {
        JitBuf *cb = &jc->coldB;
        uint32_t bbReloadCold = cb->len;
        uint32_t notObjTgt = (argc == 1u) ? strCharCodeCold : (argc == 2u ? strReplaceCold : coldIdx);
        uint32_t notCellTgt = (argc == 1u) ? arrPushCold : (argc == 0u ? arrPopCold : coldIdx);
        e_lsr64(cb, 9, 1, 48);
        e_cmp32_val(cb, 9, 0xFFFEu, 10);
        e_bcond_raw(cb, A64_NE, (int32_t)notObjTgt - (int32_t)cb->len);
        e_mov32(cb, 9, 1);
        e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
        e_add64_uxtw(cb, 10, R_CAGE, 9, 0);
        e_ldr8(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(cb, 9, CH_CELL_OBJECT);
        e_bcond_raw(cb, A64_NE, (int32_t)notCellTgt - (int32_t)cb->len);
        e_ldr32(cb, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
        uint32_t brReloadOk = e_b_raw(cb, 0);

        e_load_reg(b, 1, recvReg);
        uint32_t brNeedReload = e_cbz64_raw(b, 21, 0);
        jc_add_fixup(jc, 0, brNeedReload, FIX_BC19, TGT_COLD, bbReloadCold);
        e_mov64(b, 10, 21);
        e_mov32(b, 11, 24);
        jc_add_fixup(jc, 1, brReloadOk, FIX_B26, TGT_MAIN, b->len);
    } else {
        e_load_reg(b, 1, recvReg);
        e_lsr64(b, 9, 1, 48);
        e_cmp32_val(b, 9, 0xFFFEu, 10);
        uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD,
                     argc == 1u ? strCharCodeCold : (argc == 2u ? strReplaceCold : coldIdx));
        e_mov32(b, 9, 1);
        uint32_t brNull = e_cbz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brNull, FIX_BC19, TGT_COLD, coldIdx);
        e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = objPtr */
        e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
        uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD,
                     argc == 1u ? arrPushCold : (argc == 0u ? arrPopCold : coldIdx));
        e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w11 = shapeId */
    }

    /* Speculative monomorphic & up to 4-way polymorphic inlined leaf / baked direct call dispatch! */
    int splitCallDyn = 0;
    if (objCandCnt > 0u) {
        /* Group up to 4 shape entries into up to 4 distinct calleeFnIds (at most 2 inlined leaves!) */
        uint32_t uniqFn[4];
        uint8_t  uniqIsInl[4];
        uint32_t uniqShape[4]; /* non-zero iff ALL grouped entries share this exact shapeId */
        uint32_t uniqCnt = 0;
        uint32_t inlGroupCnt = 0;
        int8_t   candGroup[4];
        int anyInl = 0;
        for (uint32_t i = 0; i < objCandCnt; i++) {
            candGroup[i] = -1;
            int wantInl = (objCands[i].isInlineLeaf && jc->hasInlineLeaf &&
                           (!objCands[i].hasNested || jc->hasNestedInlineLeaf)) ? 1 : 0;
            for (uint32_t g = 0; g < uniqCnt; g++) {
                if (uniqFn[g] == objCands[i].calleeFnId) {
                    candGroup[i] = (int8_t)g;
                    if (uniqShape[g] != objCands[i].recvShapeId) uniqShape[g] = 0u;
                    break;
                }
            }
            if (candGroup[i] < 0 && uniqCnt < 4u) {
                if (wantInl && inlGroupCnt >= 2u) {
                    /* Cap inlined bodies at 2 per call site; use baked direct call if JIT-compiled */
                    const ChFuncMeta *cfm = &vm->funcs[objCands[i].calleeFnId];
                    if ((cfm->pad0 & CH_FUNC_FLAG_JIT) != 0u && cfm->aotFn != NULL &&
                        cfm->pad1 == (uint16_t)vm->padFast &&
                        (cfm->closureFlags & CH_FLAG_CLASS_CTOR) == 0u &&
                        argc <= cfm->numRegs && cfm->numRegs <= 255u) {
                        wantInl = 0;
                    } else {
                        continue;
                    }
                }
                if (!wantInl && !objCands[i].isDirectJit) continue;
                uint32_t g = uniqCnt++;
                uniqFn[g] = objCands[i].calleeFnId;
                uniqIsInl[g] = (uint8_t)wantInl;
                uniqShape[g] = objCands[i].recvShapeId;
                candGroup[i] = (int8_t)g;
                if (wantInl) { anyInl = 1; inlGroupCnt++; }
            }
        }

        if (uniqCnt > 0u) {
            /* Split the entire dynamic ChPic4 + megaGetCache + direct-call fallback into coldB!
             * Single 1-insn trampoline in coldB -> dynCallCold (patched locally in coldB below). */
            uint32_t bailTrampCold = jc->coldB.len;
            uint32_t brBailTramp = e_b_raw(&jc->coldB, 0);

            uint32_t brFuelMiss = 0;
            if (anyInl) {
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                brFuelMiss = e_cbnz32_raw(b, 9, 0);
            }

            uint32_t hitBrs[4];
            uint32_t hitGrp[4];
            uint32_t hitCnt = 0;
            for (uint32_t i = 0; i < objCandCnt; i++) {
                if (candGroup[i] < 0) continue;
                hitBrs[hitCnt] = jit_emit_cand_guard_and_jump(b, &objCands[i], 1);
                hitGrp[hitCnt] = (uint32_t)candGroup[i];
                hitCnt++;
            }
            uint32_t brSpecMiss = e_b_raw(b, 0);

            for (uint32_t g = 0; g < uniqCnt; g++) {
                uint32_t bodyStart = b->len;
                for (uint32_t h = 0; h < hitCnt; h++) {
                    if (hitGrp[h] == g) patch_b26_local(b, hitBrs[h], bodyStart);
                }
                if (uniqIsInl[g]) {
                    e_mov64(b, 14, 10); /* x14 = thisObjPtr */
                    jit_emit_inlined_leaf(jc, b, vm, &vm->funcs[uniqFn[g]], uniqFn[g],
                                          dst, recvReg, argc, uniqShape[g], 0,
                                          bailTrampCold, jc->inlineBaseOff, 0, 0u, 0, 0u, 0u, 0, 0u, 0,
                                          doneAllBrs, &doneAllCnt);
                } else {
                    jit_emit_baked_direct_call(jc, b, &vm->funcs[uniqFn[g]], uniqFn[g],
                                               dst, recvReg + 1u, argc, coldIdx,
                                               (uniqFn[g] == jc->curFnId) ? 1 : 0);
                    if (g + 1u < uniqCnt && doneAllCnt < 64u) doneAllBrs[doneAllCnt++] = e_b_raw(b, 0);
                }
            }

            /* Emit dynFallback in coldB so mainB stays compact and L1i-hot! */
            uint32_t dynReloadCold = jc->coldB.len;
            patch_b26_local(&jc->coldB, brBailTramp, dynReloadCold);
            e_load_reg(&jc->coldB, 1, recvReg);
            e_add64_uxtw(&jc->coldB, 10, R_CAGE, 1, 0);
            e_ldr32(&jc->coldB, 11, 10, (uint32_t)offsetof(ChCellHeader, extra));
            uint32_t dynDirectCold = jc->coldB.len;
            if (anyInl) jc_add_fixup(jc, 0, brFuelMiss, FIX_BC19, TGT_COLD, dynDirectCold);
            jc_add_fixup(jc, 0, brSpecMiss, FIX_B26, TGT_COLD, dynDirectCold);
            splitCallDyn = 1;
        }
    }

    JitBuf *db = splitCallDyn ? &jc->coldB : b;
    uint8_t dStr = splitCallDyn ? 1u : 0u;

    e_ldr32(db, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));

    e_imm64(db, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_add64_imm(db, 17, 14, 64); /* &entries[4] (kept live across foundBlk for proto mismatch retry!) */
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 13, 11);
    uint32_t brFound0 = e_bcond_raw(db, A64_EQ, 0);

    /* Megamorphic method lookup -> inline vm->megaGetCache[CH_MEGA_GET_INDEX(sh ^ objProto, globalAtom)]! */
    e_imm32(db, 9, CH_PIC_MEGA_SENTINEL);
    e_cmp32(db, 13, 9);
    uint32_t brNotMega = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(db, 9, 9, 8);
    e_cmp32(db, 9, 12);
    uint32_t brMEp0 = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMEp0, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(db, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(db, 9); /* CH_FLAG_ARGUMENTS */
    uint32_t brMArg = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMArg, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 10, (uint32_t)offsetof(ChObjectCell, proto)); /* w16 = objProto */
    uint32_t brMNoPr = e_cbz32_raw(db, 16, 0);
    jc_add_fixup(jc, dStr, brMNoPr, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(db, 0, R_VM, (uint32_t)offsetof(ChVmState, megaGetCache));
    uint32_t brMNoTab = e_cbz64_raw(db, 0, 0);
    jc_add_fixup(jc, dStr, brMNoTab, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot)); /* w15 = globalAtom */
    e_eor32_reg(db, 9, 11, 16); /* sh ^ objProto */
    e_imm32(db, 13, 2654435761u);
    e_mul32(db, 9, 9, 13);
    e_imm32(db, 13, 2246822519u);
    e_mul32(db, 13, 15, 13);
    e_eor32_reg(db, 9, 9, 13);
    e_lsr32(db, 9, 9, 21);
    e_add64_lsl1(db, 9, 9, 9);
    e_lsl64_3(db, 9, 9);
    e_add64_reg(db, 14, 0, 9); /* x14 = me */
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, shapeId));
    e_cmp32(db, 9, 11);
    uint32_t brMSh = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMSh, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, atomId));
    e_cmp32(db, 9, 15);
    uint32_t brMAt = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMAt, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, aux));
    e_cmp32(db, 9, 16);
    uint32_t brMAux = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMAux, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChMegaGetEntry, kindEpoch));
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 12);
    uint32_t brMEp = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(db, 13, 13);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_ldr32(db, 17, 14, (uint32_t)offsetof(ChMegaGetEntry, holderShape));

    /* Mega CH_PIC_PROTO_INLINE */
    e_cmp32_imm(db, 13, CH_PIC_PROTO_INLINE);
    uint32_t brMNotPI = e_bcond_raw(db, A64_NE, 0);
    e_add64_uxtw(db, 9, R_CAGE, 16, 0);
    e_ldr8(db, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 0, CH_CELL_OBJECT);
    uint32_t brMPK = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 0, 17);
    uint32_t brMPS = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPS, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMHitPI = e_b_raw(db, 0);

    /* Mega CH_PIC_PROTO_DEEP_INLINE */
    patch_b19_local(db, brMNotPI, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brMNotPD = e_bcond_raw(db, A64_NE, 0);
    e_mov32(db, 9, 16);
    e_lsr32(db, 0, 15, 16);
    e_walk_proto_hops(jc, db, 9, 0, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr8(db, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 0, CH_CELL_OBJECT);
    uint32_t brMPDK = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPDK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 0, 17);
    uint32_t brMPDS = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPDS, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMHitPD = e_b_raw(db, 0);

    /* Mega CH_PIC_PROTO_OVERFLOW */
    patch_b19_local(db, brMNotPD, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brMNotPO = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMNotPO, FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(db, 9, 16);
    e_lsr32(db, 0, 15, 16);
    e_walk_proto_hops(jc, db, 9, 0, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr8(db, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(db, 0, CH_CELL_OBJECT);
    uint32_t brMPOK = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPOK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(db, 0, 17);
    uint32_t brMPOS = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brMPOS, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brMPONoOvf = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brMPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brMHitPO = e_b_raw(db, 0);

    /* Scan entries[1..3] */
    patch_b19_local(db, brNotMega, db->len);
    uint32_t scanLoop = db->len;
    e_add64_imm(db, 14, 14, 16);
    e_cmp64(db, 14, 17);
    uint32_t brScanEnd = e_bcond_raw(db, A64_EQ, 0);
    jc_add_fixup(jc, dStr, brScanEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(db, 13, 11);
    uint32_t brFoundN = e_bcond_raw(db, A64_EQ, 0);
    e_ldr32(db, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(db, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(db, (int32_t)scanLoop - (int32_t)db->len);

    uint32_t foundBlk = db->len;
    patch_b19_local(db, brFound0, foundBlk);
    patch_b19_local(db, brFoundN, foundBlk);
    e_ldr32(db, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(db, 9, 13, 8);
    e_cmp32(db, 9, 12);
    uint32_t brBadEp = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(db, 13, 13);
    e_ldr32(db, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    /* CH_PIC_PROTO_INLINE (3) */
    e_cmp32_imm(db, 13, CH_PIC_PROTO_INLINE);
    uint32_t brNotPI = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPIZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPIZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPI = e_b_raw(db, 0);

    /* CH_PIC_PROTO_OVERFLOW (23) */
    patch_b19_local(db, brNotPI, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brNotPO = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPOZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPOZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_lsr32(db, 16, 15, 16);
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_ldr32(db, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brPONoOvf = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPO = e_b_raw(db, 0);

    /* CH_PIC_PROTO_DEEP_INLINE (22) */
    patch_b19_local(db, brNotPO, db->len);
    e_cmp32_imm(db, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brNotPD = e_bcond_raw(db, A64_NE, 0);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPDZ = e_cbz32_raw(db, 9, 0);
    jc_add_fixup(jc, dStr, brPDZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(db, 9, 16);
    e_bcond_raw(db, A64_NE, (int32_t)scanLoop - (int32_t)db->len);
    e_lsr32(db, 16, 15, 16);
    e_walk_proto_hops(jc, db, 9, 16, coldIdx);
    e_and32_ffff(db, 15, 15);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitPD = e_b_raw(db, 0);

    /* CH_PIC_OWN_INLINE (1) */
    patch_b19_local(db, brNotPD, db->len);
    e_cmp32_imm(db, 13, CH_PIC_OWN_INLINE);
    uint32_t brNotOwn = e_bcond_raw(db, A64_NE, 0);
    e_add64_imm(db, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(db, 0, 9, 15);
    uint32_t brHitOwn = e_b_raw(db, 0);

    /* CH_PIC_OWN_OVERFLOW (2) - e.g. Math.floor / sqrt / abs / ceil / trunc! */
    patch_b19_local(db, brNotOwn, db->len);
    e_cmp32_imm(db, 13, CH_PIC_OWN_OVERFLOW);
    jc_add_fixup(jc, dStr, e_bcond_raw(db, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(db, 9, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    jc_add_fixup(jc, dStr, e_cbz32_raw(db, 9, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(db, 9, R_CAGE, 9, 0);
    e_add64_imm(db, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(db, 0, 9, 15);

    /* Unpack closure SV and call directly via fastEntry +128! */
    uint32_t callSvBlk = db->len;
    patch_b26_local(db, brMHitPI, callSvBlk);
    patch_b26_local(db, brMHitPD, callSvBlk);
    patch_b26_local(db, brMHitPO, callSvBlk);
    patch_b26_local(db, brHitPI, callSvBlk);
    patch_b26_local(db, brHitPO, callSvBlk);
    patch_b26_local(db, brHitPD, callSvBlk);
    patch_b26_local(db, brHitOwn, callSvBlk);
    e_and32_7(db, 9, 0);
    e_cmp32_imm(db, 9, CH_STAG_CLOSURE);
    uint32_t brNotCl = e_bcond_raw(db, A64_NE, 0);
    jc_add_fixup(jc, dStr, brNotCl, FIX_BC19, TGT_COLD,
                 argc == 1u ? nativeMathCold : (argc == 2u ? nativeMath2Cold : coldIdx));
    e_and32_not7(db, 0, 0);
    e_movk64(db, 0, 0xFFFDu, 3);
    e_emit_direct_call(jc, db, dst, recvReg + 1u, argc, coldIdx);
    uint32_t brDynCallBack = splitCallDyn ? e_b_raw(db, 0) : 0u;

    uint32_t doneAllOff = b->len;
    for (uint32_t i = 0; i < doneAllCnt; i++) patch_b26_local(b, doneAllBrs[i], doneAllOff);
    if (splitCallDyn) jc_add_fixup(jc, 1, brDynCallBack, FIX_B26, TGT_MAIN, doneAllOff);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, doneAllOff);
    if (argc == 1u) {
        jc_add_fixup(jc, 1, arrPushBack, FIX_B26, TGT_MAIN, doneAllOff);
        jc_add_fixup(jc, 1, nativeMathBack, FIX_B26, TGT_MAIN, doneAllOff);
        jc_add_fixup(jc, 1, strCharCodeBack, FIX_B26, TGT_MAIN, doneAllOff);
    } else if (argc == 2u) {
        jc_add_fixup(jc, 1, nativeMath2Back, FIX_B26, TGT_MAIN, doneAllOff);
        jc_add_fixup(jc, 1, strReplaceBack, FIX_B26, TGT_MAIN, doneAllOff);
    } else if (argc == 0u) {
        jc_add_fixup(jc, 1, arrPopBack, FIX_B26, TGT_MAIN, doneAllOff);
    }
}

/* Zero-allocation `fn.apply(thisArg, arguments)` forwarding when `arguments` is single-use
 * and never escapes. Forwards fp->argPtr[0..fp->argc-1] directly into callee fastEntry(+128);
 * cold path materializes `arguments` and falls back to jit_h_call_method. */
static void jit_emit_apply_arguments_fast(
    JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t recvReg,
    uint32_t atomId, uint32_t icIdx, const ChFuncMeta *fm
) {
    JitBuf *cb = &jc->coldB;
    uint32_t coldIdx = cb->len;
    /* Cold fallback 1: materialize arguments from untouched fp->argPtr, store into lazyArgsReg + recvReg+2 */
    e_mov64(cb, 0, R_VM);
    e_mov64(cb, 1, R_FP);
    e_imm32(cb, 2, 0xFFFFu);
    e_add64_imm(cb, 3, R_SP, jc->scratch0Off);
    e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, loadArguments));
    e_check_status_cold(jc, cb, 1);
    e_ldr64(cb, 0, R_SP, jc->scratch0Off);
    e_store_reg(cb, 0, jc->lazyArgsReg);
    e_store_reg(cb, 0, recvReg + 2u);

    /* Cold fallback 2: arguments already materialized in regs[recvReg + 2], just call jit_h_call_method */
    uint32_t coldCallOnlyIdx = cb->len;
    e_sub64_imm(cb, R_SP, R_SP, 16);
    e_add64_imm(cb, 9, R_SP, jc->scratch0Off + 16u);
    e_str64(cb, 9, R_SP, 0);
    e_mov64(cb, 0, R_VM);
    e_mov64(cb, 1, R_FP);
    e_imm32(cb, 2, jc->numRegs);
    e_load_reg(cb, 3, recvReg);
    e_imm32(cb, 4, atomId);
    e_imm64(cb, 5, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
    uint32_t argByteOff = (recvReg + 1u) * 8u;
    if (argByteOff <= 0xFFFu) {
        e_add64_imm(cb, 6, R_REGS, argByteOff);
    } else {
        e_imm32(cb, 6, argByteOff);
        e_add64_reg(cb, 6, R_REGS, 6);
    }
    e_imm32(cb, 7, 2u);
    e_call_helper(cb, (uint32_t)offsetof(ChJitHelpers, callMethod));
    e_add64_imm(cb, R_SP, R_SP, 16);
    e_check_status_cold(jc, cb, 1);
    e_ldr64(cb, 0, R_SP, jc->scratch0Off);
    e_store_reg(cb, 0, dst);
    uint32_t brBack = e_b_raw(cb, 0);

    /* If arguments was already materialized eagerly at defPc (because fp->argPtr == fp->regs),
     * skip fast forwarding and call jit_h_call_method directly with the materialized object. */
    e_load_reg(b, 9, jc->lazyArgsReg);
    e_cmp64(b, 9, R_UNDEF);
    uint32_t brAlreadyMat = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brAlreadyMat, FIX_BC19, TGT_COLD, coldCallOnlyIdx);

    if (fm->ics == NULL || icIdx >= fm->numIcs) {
        uint32_t brC = e_b_raw(b, 0);
        jc_add_fixup(jc, 0, brC, FIX_B26, TGT_COLD, coldIdx);
        jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
        return;
    }

    /* 1. Guard !hasFuelLimit && !gcStress && aotDepth < CH_AOT_MAX_DEPTH */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    uint32_t brFu = e_cbnz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brFu, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
    uint32_t brGc = e_cbnz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brGc, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_cmp32_imm(b, 14, CH_AOT_MAX_DEPTH);
    uint32_t brDp = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brDp, FIX_BC19, TGT_COLD, coldIdx);

    /* 2. Guard recv is a plain closure with no own props (cl.pad == 0) and !CH_FLAG_CLASS_CTOR */
    e_load_reg(b, 0, recvReg);
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNc, FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(b, 2, 0); /* w2 = clOff */
    uint32_t brCz = e_cbz32_raw(b, 2, 0);
    jc_add_fixup(jc, 0, brCz, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 10, R_CAGE, 2, 0);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9); /* CH_FLAG_CLASS_CTOR */
    uint32_t brCc = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brCc, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChClosureCell, pad));
    uint32_t brOwnP = e_cbnz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brOwnP, FIX_BC19, TGT_COLD, coldIdx);

    /* 3. Verify IC[0] is CH_PIC_CLOSURE_PROTO_INLINE pointing to CH_NATIVE_FAST_FN_APPLY */
    e_ldr32(b, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
    e_imm64(b, 15, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_ldr32(b, 11, 15, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(b, 9, 11, 8);
    e_cmp32(b, 9, 12);
    uint32_t brEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 11, 11);
    e_cmp32_imm(b, 11, CH_PIC_CLOSURE_PROTO_INLINE);
    uint32_t brKd = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brKd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 15, (uint32_t)offsetof(ChPicEntry, aux)); /* holderOff = functionProto */
    uint32_t brHz = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brHz, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr32(b, 11, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_ldr32(b, 12, 15, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 11, 12);
    uint32_t brSh = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brSh, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 11, 15, (uint32_t)offsetof(ChPicEntry, slot));
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 9, 9, 11); /* sv of Function.prototype.apply */
    e_and32_7(b, 11, 9);
    uint32_t brNfTag = e_cbnz32_raw(b, 11, 0);
    jc_add_fixup(jc, 0, brNfTag, FIX_BC19, TGT_COLD, coldIdx);
    uint32_t brNfZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brNfZ, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 11, CH_CELL_NATIVE_FN);
    uint32_t brNfK = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNfK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x80(b, 11); /* CH_FLAG_JSI_HOST_FN */
    uint32_t brNfH = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNfH, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr16(b, 11, 9, (uint32_t)offsetof(ChCellHeader, aux));
    e_cmp32_imm(b, 11, CH_NATIVE_FAST_FN_APPLY);
    uint32_t brNotAp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotAp, FIX_BC19, TGT_COLD, coldIdx);

    /* 4. Check calleeFnId < numFuncs, active realm, PLAIN_FN_PROTO, CH_FUNC_FLAG_JIT, aotFn != NULL */
    e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w3 = calleeFnId */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
    e_cmp32(b, 3, 9);
    uint32_t brFid = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brFid, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, funcs));
    e_imm32(b, 12, (uint32_t)sizeof(ChFuncMeta));
    e_madd64(b, 11, 3, 12, 11); /* x11 = cfm */
    e_ldr16(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad1));
    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, padFast));
    e_cmp32(b, 9, 10);
    uint32_t brP1 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brP1, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad0));
    e_tst32_0x20(b, 9); /* CH_FUNC_FLAG_PLAIN_FN_PROTO */
    uint32_t brNoPlain = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brNoPlain, FIX_BC19, TGT_COLD, coldIdx);
    e_tst32_0x80(b, 9); /* CH_FUNC_FLAG_JIT */
    uint32_t brNoJit = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brNoJit, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(b, 16, 11, (uint32_t)offsetof(ChFuncMeta, aotFn));
    uint32_t brNoFn = e_cbz64_raw(b, 16, 0);
    jc_add_fixup(jc, 0, brNoFn, FIX_BC19, TGT_COLD, coldIdx);

    /* 5. Check frame/reg bounds and fp->argc <= cfm->numRegs */
    e_ldr16(b, 6, R_FP, (uint32_t)offsetof(ChCallFrame, argc)); /* w6 = fwdArgc */
    e_ldr16(b, 4, 11, (uint32_t)offsetof(ChFuncMeta, numRegs)); /* w4 = cRegs */
    e_cmp32(b, 6, 4);
    uint32_t brArity = e_bcond_raw(b, A64_HI, 0);
    jc_add_fixup(jc, 0, brArity, FIX_BC19, TGT_COLD, coldIdx);
    e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
    e_add64_reg(b, 12, R_FP, 12); /* x12 = nxt */
    e_ldr64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
    e_cmp64(b, 12, 9);
    uint32_t brFr = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brFr, FIX_BC19, TGT_COLD, coldIdx);
    uint32_t callerRegBytes = jc->numRegs * 8u;
    if (callerRegBytes <= 0xFFFu) e_add64_imm(b, 13, R_REGS, callerRegBytes);
    else { e_imm32(b, 13, callerRegBytes); e_add64_reg(b, 13, R_REGS, 13); }
    e_add64_uxtw(b, 9, 13, 4, 3);
    e_ldr64(b, 10, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
    e_cmp64(b, 9, 10);
    uint32_t brRg = e_bcond_raw(b, A64_HI, 0);
    jc_add_fixup(jc, 0, brRg, FIX_BC19, TGT_COLD, coldIdx);

    /* 6. Copy fp->argPtr[0..fwdArgc-1] into newRegs[0..fwdArgc-1], fill rest with UNDEFINED */
    e_ldr64(b, 7, R_FP, (uint32_t)offsetof(ChCallFrame, argPtr));
    e_movz32(b, 8, 0, 0);
    uint32_t brCopySkip = e_cbz32_raw(b, 6, 0);
    uint32_t copyLoop = b->len;
    e_ldr64_idx(b, 9, 7, 8);
    e_str64_idx(b, 9, 13, 8);
    e_add32_imm(b, 8, 8, 1);
    e_cmp32(b, 8, 6);
    e_bcond_raw(b, A64_LO, (int32_t)copyLoop - (int32_t)b->len);
    patch_b19_local(b, brCopySkip, b->len);

    e_cmp32(b, 8, 4);
    uint32_t brFillSkip = e_bcond_raw(b, A64_HS, 0);
    uint32_t fillLoop = b->len;
    e_str64_idx(b, R_UNDEF, 13, 8);
    e_add32_imm(b, 8, 8, 1);
    e_cmp32(b, 8, 4);
    e_bcond_raw(b, A64_LO, (int32_t)fillLoop - (int32_t)b->len);
    patch_b19_local(b, brFillSkip, b->len);

    /* 7. Populate nxt frame (thisVal = regs[recvReg + 1]) and call fastEntry(+128)! */
    e_load_reg(b, 1, recvReg + 1u);
    e_str64(b, 13, 12, (uint32_t)offsetof(ChCallFrame, regs));
    e_str64(b, 13, 12, (uint32_t)offsetof(ChCallFrame, argPtr));
    e_str32(b, 3, 12, (uint32_t)offsetof(ChCallFrame, fnId));
    e_str32(b, 2, 12, (uint32_t)offsetof(ChCallFrame, closure));
    e_str64(b, 1, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
    e_str64(b, R_UNDEF, 12, (uint32_t)offsetof(ChCallFrame, newTarget));
    e_str16(b, 6, 12, (uint32_t)offsetof(ChCallFrame, argc));
    e_str8(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, tryDepth));
    e_str32(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, pad));
    e_str64(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, savedIp)); /* no interpreter ip (JSVM.framePc) */

    e_str64(b, 12, R_VM, (uint32_t)offsetof(ChVmState, fp));
    e_add32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

    e_add64_imm(b, 16, 16, CH_JIT_FAST_ENTRY_BYTES);
    e_mov64(b, 0, 12);
    e_mov64(b, 1, 13);
    e_blr(b, 16);

    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_sub32_imm(b, 14, 14, 1);
    e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

    e_check_status_cold(jc, b, 0);
    e_store_reg(b, 1, dst);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
}

/* Emit exact JS truthiness test on x0. Appends B26 branch indices to outTrue / outFalse.
 * Only BigInt (CH_CELL_BIGINT) or unknown tags jump to coldIdx. Clobbers x9, x10, d0. */
static void e_emit_truthy_test(
    JitCtx *jc, JitBuf *b, uint32_t coldIdx,
    uint32_t outTrue[8], uint32_t *outTrueCnt,
    uint32_t outFalse[8], uint32_t *outFalseCnt
) {
    *outTrueCnt = 0; *outFalseCnt = 0;
    /* Fast check: number (< R_TAGBASE) */
    e_cmp64(b, 0, R_TAGBASE);
    uint32_t brNotNum = e_bcond_raw(b, A64_HS, 0);
    e_fmov_d_x(b, 0, 0);
    e_fcmp0(b, 0);
    uint32_t brZero = e_bcond_raw(b, A64_EQ, 0);
    uint32_t brNan = e_bcond_raw(b, A64_VS, 0);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);
    uint32_t numF = b->len;
    patch_b19_local(b, brZero, numF);
    patch_b19_local(b, brNan, numF);
    outFalse[(*outFalseCnt)++] = e_b_raw(b, 0);

    patch_b19_local(b, brNotNum, b->len);
    e_lsr64(b, 9, 0, 48);
    /* Object (0xFFFE): always truthy (BigInt & Symbol use CH_PTAG_CELL = 0xFFFF) */
    e_cmp32_val(b, 9, 0xFFFEu, 10);
    uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);

    /* Closure (0xFFFD): always true */
    patch_b19_local(b, brNotObj, b->len);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    uint32_t brNotCl = e_bcond_raw(b, A64_NE, 0);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);

    /* String (0xFFFC): true iff hdr.extra (length) != 0 */
    patch_b19_local(b, brNotCl, b->len);
    e_cmp32_val(b, 9, 0xFFFCu, 10);
    uint32_t brNotStr = e_bcond_raw(b, A64_NE, 0);
    e_add64_uxtw(b, 10, R_CAGE, 0, 0);
    e_ldr32(b, 10, 10, (uint32_t)offsetof(ChCellHeader, extra));
    uint32_t brEmptyStr = e_cbz32_raw(b, 10, 0);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);
    patch_b19_local(b, brEmptyStr, b->len);
    outFalse[(*outFalseCnt)++] = e_b_raw(b, 0);

    /* Immediates: TRUE, FALSE, UNDEFINED, NULL */
    patch_b19_local(b, brNotStr, b->len);
    e_imm64(b, 9, CH_ETAG_TRUE);
    e_cmp64(b, 0, 9);
    uint32_t brNotT = e_bcond_raw(b, A64_NE, 0);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);

    patch_b19_local(b, brNotT, b->len);
    e_imm64(b, 9, CH_ETAG_FALSE);
    e_cmp64(b, 0, 9);
    uint32_t brF1 = e_bcond_raw(b, A64_EQ, 0);
    e_cmp64(b, 0, R_UNDEF);
    uint32_t brF2 = e_bcond_raw(b, A64_EQ, 0);
    e_imm64(b, 9, CH_ETAG_NULL);
    e_cmp64(b, 0, 9);
    uint32_t brF3 = e_bcond_raw(b, A64_EQ, 0);
    uint32_t brCold = e_b_raw(b, 0);
    jc_add_fixup(jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);

    uint32_t immF = b->len;
    patch_b19_local(b, brF1, immF);
    patch_b19_local(b, brF2, immF);
    patch_b19_local(b, brF3, immF);
    outFalse[(*outFalseCnt)++] = e_b_raw(b, 0);
}

/* Emit exact fast inline equality test for EQ/NEQ/STRICT_EQ/STRICT_NEQ on x0 (lhs), x1 (rhs).
 * Appends B26 branches for "equal" (outEq) and "not equal" (outNe). Slow cases jump to coldIdx. */
static void e_emit_eq_test(
    JitCtx *jc, JitBuf *b, int isStrict, uint32_t coldIdx,
    uint32_t outEq[8], uint32_t *outEqCnt,
    uint32_t outNe[8], uint32_t *outNeCnt
) {
    *outEqCnt = 0; *outNeCnt = 0;
    /* Both numbers (< R_TAGBASE) -> fcmp */
    e_cmp64(b, 0, R_TAGBASE);
    uint32_t brLNon = e_bcond_raw(b, A64_HS, 0);
    e_cmp64(b, 1, R_TAGBASE);
    uint32_t brRNon = e_bcond_raw(b, A64_HS, 0);
    e_fmov_d_x(b, 0, 0);
    e_fmov_d_x(b, 1, 1);
    e_fcmp(b, 0, 1);
    uint32_t brNumNe = e_bcond_raw(b, A64_NE, 0);
    outEq[(*outEqCnt)++] = e_b_raw(b, 0);
    patch_b19_local(b, brNumNe, b->len);
    outNe[(*outNeCnt)++] = e_b_raw(b, 0);

    /* At least one operand >= R_TAGBASE (never NaN if x0 == x1!) */
    uint32_t nonNumBlk = b->len;
    patch_b19_local(b, brLNon, nonNumBlk);
    patch_b19_local(b, brRNon, nonNumBlk);

    if (isStrict) {
        /* Exact bitwise match -> ALWAYS equal (since >= R_TAGBASE cannot be NaN) */
        e_cmp64(b, 0, 1);
        uint32_t brNotSame = e_bcond_raw(b, A64_NE, 0);
        outEq[(*outEqCnt)++] = e_b_raw(b, 0);

        patch_b19_local(b, brNotSame, b->len);
        /* Different 16-bit tags -> ALWAYS not strictly equal */
        e_lsr64(b, 9, 0, 48);
        e_lsr64(b, 10, 1, 48);
        e_cmp32(b, 9, 10);
        uint32_t brSameTag = e_bcond_raw(b, A64_EQ, 0);
        outNe[(*outNeCnt)++] = e_b_raw(b, 0);

        patch_b19_local(b, brSameTag, b->len);
        /* Both strings (0xFFFC) or both cells/BigInts (0xFFFF) -> cold (value comparison) */
        e_cmp32_val(b, 9, 0xFFFCu, 11);
        uint32_t brStr = e_bcond_raw(b, A64_EQ, 0);
        jc_add_fixup(jc, 0, brStr, FIX_BC19, TGT_COLD, coldIdx);
        e_cmp32_val(b, 9, 0xFFFFu, 11);
        uint32_t brCell = e_bcond_raw(b, A64_EQ, 0);
        jc_add_fixup(jc, 0, brCell, FIX_BC19, TGT_COLD, coldIdx);
        outNe[(*outNeCnt)++] = e_b_raw(b, 0);
    } else {
        /* Loose equality (== / !=):
         * 1. Check x0 == x1 -> equal! */
        e_cmp64(b, 0, 1);
        uint32_t brNotSame = e_bcond_raw(b, A64_NE, 0);
        outEq[(*outEqCnt)++] = e_b_raw(b, 0);

        patch_b19_local(b, brNotSame, b->len);
        /* 2. Fast null / undefined checks (x == null, x != null, x == undefined) */
        e_imm64(b, 11, CH_ETAG_NULL);
        e_cmp64(b, 1, 11);
        uint32_t brRNull = e_bcond_raw(b, A64_EQ, 0);
        e_cmp64(b, 1, R_UNDEF);
        uint32_t brRNotNU = e_bcond_raw(b, A64_NE, 0);
        patch_b19_local(b, brRNull, b->len);
        /* rhs is null/undefined -> equal iff lhs is null/undefined */
        e_cmp64(b, 0, 11);
        uint32_t brLNU1 = e_bcond_raw(b, A64_EQ, 0);
        e_cmp64(b, 0, R_UNDEF);
        uint32_t brLNotNU = e_bcond_raw(b, A64_NE, 0);
        patch_b19_local(b, brLNU1, b->len);
        outEq[(*outEqCnt)++] = e_b_raw(b, 0);
        patch_b19_local(b, brLNotNU, b->len);
        outNe[(*outNeCnt)++] = e_b_raw(b, 0);

        patch_b19_local(b, brRNotNU, b->len);
        /* If lhs is null/undefined (and rhs wasn't) -> NOT equal! */
        e_cmp64(b, 0, 11);
        uint32_t brLNU2 = e_bcond_raw(b, A64_EQ, 0);
        e_cmp64(b, 0, R_UNDEF);
        uint32_t brLNotNU2 = e_bcond_raw(b, A64_NE, 0);
        patch_b19_local(b, brLNU2, b->len);
        outNe[(*outNeCnt)++] = e_b_raw(b, 0);

        patch_b19_local(b, brLNotNU2, b->len);
        /* 3. Fast distinct objects (0xFFFE) / closures (0xFFFD) -> NOT equal! */
        e_lsr64(b, 9, 0, 48);
        e_lsr64(b, 10, 1, 48);
        e_cmp32(b, 9, 10);
        uint32_t brDiffTag = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brDiffTag, FIX_BC19, TGT_COLD, coldIdx);
        e_cmp32_val(b, 9, 0xFFFDu, 11);
        uint32_t brBothCl = e_bcond_raw(b, A64_EQ, 0);
        e_cmp32_val(b, 9, 0xFFFEu, 11);
        uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
        jc_add_fixup(jc, 0, brNotObj, FIX_BC19, TGT_COLD, coldIdx);
        patch_b19_local(b, brBothCl, b->len);
        outNe[(*outNeCnt)++] = e_b_raw(b, 0);
    }
}

/* Inline 1-hop OrdinaryHasInstance test for `x0 (lhs) instanceof x1 (rhs)`.
 * Matches ch_aot_instanceof_inline bit-for-bit. Clobbers ONLY x9, x10, x11, x12. */
static void e_emit_instanceof_test(
    JitCtx *jc, JitBuf *b, uint32_t coldIdx,
    uint32_t outTrue[4], uint32_t *outTrueCnt,
    uint32_t outFalse[4], uint32_t *outFalseCnt
) {
    *outTrueCnt = 0; *outFalseCnt = 0;
    /* 1. Guard vm->hasInstanceDefined == 0 && rhs is plain constructible closure (cl.pad == 0, cl.env != 0) */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasInstanceDefined));
    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_lsr64(b, 9, 1, 48);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(b, 9, 1);
    jc_add_fixup(jc, 0, e_cbz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x80(b, 9); /* CH_FLAG_NON_CTOR */
    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChClosureCell, pad));
    jc_add_fixup(jc, 0, e_cbnz32_raw(b, 9, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 12, 10, (uint32_t)offsetof(ChClosureCell, env)); /* w12 = targetProto */
    jc_add_fixup(jc, 0, e_cbz32_raw(b, 12, 0), FIX_BC19, TGT_COLD, coldIdx);

    /* 2. Check lhs: primitives -> false, closures -> cold, objects/arrays -> 1-hop proto check */
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 10);
    uint32_t brIsObj = e_bcond_raw(b, A64_EQ, 0);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_EQ, 0), FIX_BC19, TGT_COLD, coldIdx);
    outFalse[(*outFalseCnt)++] = e_b_raw(b, 0);

    patch_b19_local(b, brIsObj, b->len);
    e_mov32(b, 9, 0);
    uint32_t brLhsZ = e_cbz32_raw(b, 9, 0);
    e_add64_uxtw(b, 10, R_CAGE, 9, 0);
    e_ldr8(b, 11, 10, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 11, CH_CELL_OBJECT);
    uint32_t brNotObjK = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brHaveProto = e_b_raw(b, 0);

    patch_b19_local(b, brNotObjK, b->len);
    e_cmp32_imm(b, 11, CH_CELL_ARRAY);
    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));

    patch_b26_local(b, brHaveProto, b->len);
    e_cmp32(b, 9, 12);
    uint32_t brHit = e_bcond_raw(b, A64_EQ, 0);
    uint32_t brNullP = e_cbz32_raw(b, 9, 0);
    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, objectProto));
    e_cmp32(b, 9, 11);
    jc_add_fixup(jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
    /* w9 == vm->objectProto && w9 != w12 -> Object.prototype is root, so definitely false! */
    uint32_t fBlk = b->len;
    patch_b19_local(b, brLhsZ, fBlk);
    patch_b19_local(b, brNullP, fBlk);
    outFalse[(*outFalseCnt)++] = e_b_raw(b, 0);

    patch_b19_local(b, brHit, b->len);
    outTrue[(*outTrueCnt)++] = e_b_raw(b, 0);
}

/* -------------------------------------------------------------------------
 * Main ARM64 Function Compiler
 * ------------------------------------------------------------------------- */

/* Returns 1 iff objReg (or any `this` alias when isThisObj!=0) is used again as the receiver of a
 * GET_PROP / SET_PROP / CALL_METHOD later in the same basic block before any call, jump, or overwrite. */
static int jit_reg_reused_as_obj_in_bb(
    const uint32_t *canon, uint32_t codeLen, const uint8_t *isTarget,
    uint32_t nextPc, uint32_t objReg, int isThisObj
) {
    uint64_t alias[4] = {0, 0, 0, 0};
    alias[objReg >> 6] |= (UINT64_C(1) << (objReg & 63u));
    uint32_t steps = 0;
    for (uint32_t p = nextPc; p < codeLen && steps < 24u; steps++) {
        if (isTarget[p]) return 0;
        uint32_t w = canon[p];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        if (op == CH_OP_GET_PROP) {
            if (((alias[rb >> 6] >> (rb & 63u)) & 1u) != 0u) return 1;
            alias[a >> 6] &= ~(UINT64_C(1) << (a & 63u));
        } else if (op == CH_OP_SET_PROP) {
            if (((alias[a >> 6] >> (a & 63u)) & 1u) != 0u) return 1;
            return 0; /* different SET_PROP overwrites bbObj */
        } else if (op == CH_OP_CALL_METHOD) {
            return (((alias[rb >> 6] >> (rb & 63u)) & 1u) != 0u) ? 1 : 0;
        } else if (op == CH_OP_LOAD_THIS) {
            if (isThisObj && rb <= 1u) alias[a >> 6] |= (UINT64_C(1) << (a & 63u));
            else alias[a >> 6] &= ~(UINT64_C(1) << (a & 63u));
        } else if (op == CH_OP_MOVE) {
            uint64_t bit = UINT64_C(1) << (a & 63u);
            if (((alias[rb >> 6] >> (rb & 63u)) & 1u) != 0u) alias[a >> 6] |= bit;
            else alias[a >> 6] &= ~bit;
        } else if (op == CH_OP_JMP || op == CH_OP_RET || op == CH_OP_THROW ||
                   op == CH_OP_CALL || op == CH_OP_CALL_THIS || op == CH_OP_TAIL_CALL || op == CH_OP_CONSTRUCT ||
                   op == CH_OP_SET_PROTO || op == CH_OP_SUPER_INIT ||
                   op == CH_OP_SWITCH_INT || op == CH_OP_SWITCH_STR) {
            return 0;
        } else if (op != CH_OP_NOP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                   op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
                   op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH &&
                   op != CH_OP_ENTER_TRY && op != CH_OP_LEAVE_TRY) {
            alias[a >> 6] &= ~(UINT64_C(1) << (a & 63u));
        }
        p += jit_insn_words(w);
    }
    return 0;
}

int32_t chamois_jit_compile_fn(ChVmState *vm, uint32_t fnId) {
    if (!vm || !vm->jitState || fnId >= vm->numFuncs) return 0;
    ChJitState *jst = (ChJitState *)vm->jitState;
    ChFuncMeta *fm = &vm->funcs[fnId];
    if (fm->aotFn != NULL) return 1;
    if (fm->code == NULL || fm->codeLen == 0u || fm->codeLen > CH_JIT_MAX_CODE_LEN) return 0;
    if (fm->code == chamois_interp_prep_stub_ptr() || fm->code == chamois_interp_empty_code_ptr()) return 0;
    if ((fm->pad0 & CH_FUNC_FLAG_COLD) != 0u) return 0;
    if (fm->numIcs > 0u && fm->ics == NULL) return 0;
    if (fm->numRegs > 255u) return 0;

    const uint32_t codeLen = fm->codeLen;
    uint32_t *canon = (uint32_t *)malloc((size_t)codeLen * 4u);
    uint8_t *isTarget = (uint8_t *)calloc(codeLen + 1u, 1u);
    if (!canon || !isTarget) { free(canon); free(isTarget); return 0; }
    chamois_interp_unfuse_copy(fm->code, canon, codeLen);

    int hasTry = 0, usesConsts = 0;
    {
        uint32_t pc = 0;
        while (pc < codeLen) {
            uint32_t w = canon[pc];
            uint32_t op = w & 0xFFu;
            if (op >= CH_OP_COUNT) { free(canon); free(isTarget); return 0; }
            if (op == CH_OP_LOAD_CONST) usesConsts = 1;
            if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE || op == CH_OP_ENTER_TRY) {
                int32_t sbx = (int32_t)(int16_t)(w >> 16);
                int64_t tgt = (int64_t)pc + 1 + (int64_t)sbx;
                if (tgt < 0 || tgt >= (int64_t)codeLen) { free(canon); free(isTarget); return 0; }
                isTarget[(uint32_t)tgt] |= (op == CH_OP_ENTER_TRY) ? 2u : 1u;
                if (op == CH_OP_ENTER_TRY) hasTry = 1;
            } else if (op == CH_OP_SWITCH_INT) {
                uint32_t range = w >> 16;
                uint32_t total = 3u + range;
                if (range < 4u || range > 1024u || pc + total > codeLen) { free(canon); free(isTarget); return 0; }
                int64_t base = (int64_t)(pc + total);
                int32_t defRel; memcpy(&defRel, &canon[pc + 2u], 4);
                int64_t defTgt = base + (int64_t)defRel;
                if (defTgt < 0 || defTgt >= (int64_t)codeLen) { free(canon); free(isTarget); return 0; }
                isTarget[(uint32_t)defTgt] |= 1u;
                for (uint32_t si = 0; si < range; si++) {
                    int32_t rel; memcpy(&rel, &canon[pc + 3u + si], 4);
                    int64_t tgt = base + (int64_t)rel;
                    if (tgt < 0 || tgt >= (int64_t)codeLen) { free(canon); free(isTarget); return 0; }
                    isTarget[(uint32_t)tgt] |= 1u;
                }
            } else if (op == CH_OP_SWITCH_STR) {
                uint32_t log2Sz = w >> 16;
                if (log2Sz < 3u || log2Sz > 10u) { free(canon); free(isTarget); return 0; }
                uint32_t sz = 1u << log2Sz;
                uint32_t total = 2u + (sz << 1);
                if (pc + total > codeLen) { free(canon); free(isTarget); return 0; }
                int64_t base = (int64_t)(pc + total);
                int32_t defRel; memcpy(&defRel, &canon[pc + 1u], 4);
                int64_t defTgt = base + (int64_t)defRel;
                if (defTgt < 0 || defTgt >= (int64_t)codeLen) { free(canon); free(isTarget); return 0; }
                isTarget[(uint32_t)defTgt] |= 1u;
                for (uint32_t si = 0; si < sz; si++) {
                    if (canon[pc + 2u + (si << 1)] != 0xFFFFFFFFu) {
                        int32_t rel; memcpy(&rel, &canon[pc + 3u + (si << 1)], 4);
                        int64_t tgt = base + (int64_t)rel;
                        if (tgt < 0 || tgt >= (int64_t)codeLen) { free(canon); free(isTarget); return 0; }
                        isTarget[(uint32_t)tgt] |= 1u;
                    }
                }
            }
            pc += jit_insn_words(w);
        }
    }
    int hasBbObjReuse = 0;
    {
        uint64_t scanThis[4] = {0, 0, 0, 0};
        for (uint32_t p = 0; p < codeLen; ) {
            if (isTarget[p]) scanThis[0] = scanThis[1] = scanThis[2] = scanThis[3] = 0;
            uint32_t w = canon[p];
            uint32_t op = w & 0xFFu;
            uint32_t ra = (w >> 8) & 0xFFu;
            uint32_t rbb = (w >> 16) & 0xFFu;
            uint32_t nxt = p + jit_insn_words(w);
            if (op == CH_OP_LOAD_THIS && rbb <= 1u) {
                scanThis[ra >> 6] |= (UINT64_C(1) << (ra & 63u));
            } else if (op == CH_OP_MOVE) {
                uint64_t bit = UINT64_C(1) << (ra & 63u);
                if (((scanThis[rbb >> 6] >> (rbb & 63u)) & 1u) != 0u) scanThis[ra >> 6] |= bit;
                else scanThis[ra >> 6] &= ~bit;
            } else if (op == CH_OP_GET_PROP && ra != rbb) {
                int isT = (int)((scanThis[rbb >> 6] >> (rbb & 63u)) & 1u);
                if (jit_reg_reused_as_obj_in_bb(canon, codeLen, isTarget, nxt, rbb, isT)) {
                    hasBbObjReuse = 1; break;
                }
                scanThis[ra >> 6] &= ~(UINT64_C(1) << (ra & 63u));
            } else if (op == CH_OP_SET_PROP) {
                int isT = (int)((scanThis[ra >> 6] >> (ra & 63u)) & 1u);
                if (jit_reg_reused_as_obj_in_bb(canon, codeLen, isTarget, nxt, ra, isT)) {
                    hasBbObjReuse = 1; break;
                }
            } else if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                       op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
                       op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH &&
                       op != CH_OP_RET && op != CH_OP_THROW && op != CH_OP_ENTER_TRY && op != CH_OP_LEAVE_TRY &&
                       op != CH_OP_SET_PROTO && op != CH_OP_SWITCH_INT && op != CH_OP_SWITCH_STR) {
                scanThis[ra >> 6] &= ~(UINT64_C(1) << (ra & 63u));
            }
            p = nxt;
        }
    }

    JitLoopInfo loops[JIT_MAX_LOOPS];
    uint32_t numLoops = jit_find_promo_loops(canon, codeLen, hasTry, fm, isTarget, loops);

    int hasIntLoop = 0, hasDoubleLoop = 0;
    for (uint32_t li = 0; li < numLoops; li++) {
        if (loops[li].isIntLoop) hasIntLoop = 1;
        else hasDoubleLoop = 1;
    }

    JitCtx jc;
    memset(&jc, 0, sizeof(jc));
    jb_init(&jc.mainB, codeLen * 16u + 256u);
    jb_init(&jc.coldB, codeLen * 8u + 256u);
    jc.pcOff = (uint32_t *)malloc((size_t)(codeLen + 1u) * 4u);
    uint32_t *genericPcOff = (uint32_t *)malloc((size_t)(codeLen + 1u) * 4u);
    jc.codeLen = codeLen;
    jc.numRegs = fm->numRegs;
    jc.curFnId = fnId;
    jc.usesConsts = usesConsts;
    jc.hasIntLoop = hasIntLoop;
    jc.hasDoubleLoop = hasDoubleLoop;
    jc.hasLoopOpt = (numLoops > 0u) ? 1 : 0;
    jc.hasBbObjCache = hasBbObjReuse;
    jc.hasTry = hasTry;
    jc.lazyArgsDefPc = 0xFFFFFFFFu;
    jc.lazyArgsMovePc = 0xFFFFFFFFu;
    jc.lazyArgsCallPc = 0xFFFFFFFFu;

    /* Pre-scan for inlineable leaf CALL_METHOD / CALL / CONSTRUCT sites so fastEntry frame size includes inline slices */
    {
        int32_t scanGlob[256];
        uint8_t scanPeekValid[256];
        uint32_t scanPeekSv[256];
        for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
        memset(scanPeekValid, 0, sizeof(scanPeekValid));
        uint32_t cCanonTmp[JIT_INL_MAX_WORDS];
        for (uint32_t p = 0; p < codeLen; ) {
            if (isTarget[p]) {
                for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
                memset(scanPeekValid, 0, sizeof(scanPeekValid));
            }
            uint32_t w = canon[p];
            uint32_t op = w & 0xFFu;
            uint32_t ra = (w >> 8) & 0xFFu;
            uint32_t rbb = (w >> 16) & 0xFFu;
            uint32_t rcc = (w >> 24) & 0xFFu;
            if (op == CH_OP_GET_GLOBAL && p + 1u < codeLen) {
                uint32_t ic = canon[p + 1u] >> 16;
                scanGlob[ra] = (int32_t)ic;
                uint32_t gsv = 0;
                if (fm->ics != NULL && ic < fm->numIcs && jit_peek_global_sv(vm, &fm->ics[ic], &gsv)) {
                    scanPeekValid[ra] = 1u; scanPeekSv[ra] = gsv;
                } else {
                    scanPeekValid[ra] = 0u;
                }
            } else if (op == CH_OP_GET_PROP && p + 1u < codeLen) {
                uint32_t ic = canon[p + 1u] >> 16;
                scanGlob[ra] = -1;
                uint32_t psv = 0;
                if (scanPeekValid[rbb] && fm->ics != NULL && ic < fm->numIcs &&
                    jit_peek_prop_sv(vm, scanPeekSv[rbb], &fm->ics[ic], &psv)) {
                    scanPeekValid[ra] = 1u; scanPeekSv[ra] = psv;
                } else {
                    scanPeekValid[ra] = 0u;
                }
            } else if (op == CH_OP_MOVE) {
                scanGlob[ra] = scanGlob[rbb];
                scanPeekValid[ra] = scanPeekValid[rbb];
                scanPeekSv[ra] = scanPeekSv[rbb];
            } else if (op == CH_OP_CALL_METHOD && p + 1u < codeLen) {
                uint32_t ic = canon[p + 1u] >> 16;
                JitMethodCand tmpC[4];
                uint32_t n = jit_resolve_method_cands(vm, fm, fnId, fnId, ic, scanGlob[rbb],
                                                      scanPeekValid[rbb], scanPeekSv[rbb], rcc, tmpC, 0, 0u);
                for (uint32_t ci = 0; ci < n; ci++) {
                    if (tmpC[ci].isInlineLeaf) {
                        jc.hasInlineLeaf = 1;
                        if (tmpC[ci].hasNested) jc.hasNestedInlineLeaf = 1;
                    }
                }
                if (jc.hasInlineLeaf && jc.hasNestedInlineLeaf) break;
                for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
                scanPeekValid[ra] = 0u;
            } else if (op == CH_OP_CALL) {
                uint32_t gsv = 0;
                int hasGsv = 0;
                if (scanGlob[rbb] >= 0 && fm->ics != NULL && (uint32_t)scanGlob[rbb] < fm->numIcs) {
                    hasGsv = jit_peek_global_sv(vm, &fm->ics[(uint32_t)scanGlob[rbb]], &gsv);
                } else if (scanPeekValid[rbb]) {
                    gsv = scanPeekSv[rbb]; hasGsv = 1;
                }
                if (hasGsv && (gsv & CH_STAG_MASK) == CH_STAG_CLOSURE && (gsv & ~7u) != 0u) {
                    ChClosureCell gcl;
                    memcpy(&gcl, vm->cageBase + (gsv & ~7u), sizeof(gcl));
                    if (gcl.header.kind == CH_CELL_CLOSURE && gcl.header.extra < vm->numFuncs) {
                        uint8_t cMut = 0, cNest = 0;
                        if (jit_can_inline_leaf(vm, fm, fnId, fnId, gcl.header.extra, 0, 0u, 0, 0u, cCanonTmp, &cMut, &cNest)) {
                            jc.hasInlineLeaf = 1;
                            if (cNest) jc.hasNestedInlineLeaf = 1;
                        }
                    }
                }
                if (jc.hasInlineLeaf && jc.hasNestedInlineLeaf) break;
                for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
                scanPeekValid[ra] = 0u;
            } else if (op == CH_OP_CONSTRUCT) {
                if (scanPeekValid[rbb]) {
                    JitCtorCand cc;
                    if (jit_resolve_ctor_cand(vm, fm, fnId, scanPeekSv[rbb], 0u, &cc)) {
                        jc.hasInlineLeaf = 1;
                        if (cc.hasNested) jc.hasNestedInlineLeaf = 1;
                    }
                }
                if (jc.hasInlineLeaf && jc.hasNestedInlineLeaf) break;
                for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
                scanPeekValid[ra] = 0u;
            } else if (op == CH_OP_CALL_THIS || op == CH_OP_TAIL_CALL) {
                for (uint32_t r = 0; r < 256u; r++) scanGlob[r] = -1;
                scanPeekValid[ra] = 0u;
            } else if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                       op != CH_OP_SET_PROP && op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
                       op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH) {
                scanGlob[ra] = -1;
                scanPeekValid[ra] = 0u;
            }
            p += jit_insn_words(w);
        }
    }
    if (!hasTry && (fm->numParams == 0u || (fm->pad0 & CH_FUNC_FLAG_STRICT) != 0u) && codeLen >= 3u) {
        uint32_t defPc = 0xFFFFFFFFu, argsReg = 0;
        int ok = 1;
        for (uint32_t p = 0; p < codeLen; ) {
            uint32_t w = canon[p];
            uint32_t op = w & 0xFFu;
            if (op == CH_OP_LOAD_ARGUMENTS) {
                if ((w >> 16) == 0xFFFFu && defPc == 0xFFFFFFFFu && p < 64u) {
                    defPc = p;
                    argsReg = (w >> 8) & 0xFFu;
                } else {
                    ok = 0;
                    break;
                }
            }
            p += jit_insn_words(w);
        }
        if (ok && defPc != 0xFFFFFFFFu) {
            /* Ensure no jump targets <= defPc (defPc runs once in prologue) */
            for (uint32_t q = 0; q <= defPc; q++) {
                if (isTarget[q]) { ok = 0; break; }
            }
        }
        if (ok && defPc != 0xFFFFFFFFu) {
            uint32_t useCount = 0;
            uint32_t movePc = 0xFFFFFFFFu, callPc = 0xFFFFFFFFu;
            for (uint32_t p = defPc + 1u; p < codeLen; ) {
                uint32_t w = canon[p];
                uint32_t op = w & 0xFFu;
                uint32_t ra = (w >> 8) & 0xFFu;
                uint32_t rbb = (w >> 16) & 0xFFu;
                uint32_t rcc = (w >> 24) & 0xFFu;
                if (jit_insn_reads_reg(w, argsReg)) {
                    useCount++;
                    if (useCount > 1u) { ok = 0; break; }
                    if (op == CH_OP_MOVE && rbb == argsReg && p + 2u < codeLen && !isTarget[p + 1u]) {
                        uint32_t w2 = canon[p + 1u];
                        uint32_t op2 = w2 & 0xFFu;
                        uint32_t b2 = (w2 >> 16) & 0xFFu;
                        uint32_t c2 = (w2 >> 24) & 0xFFu;
                        if (op2 == CH_OP_CALL_METHOD && c2 == 2u && ra == b2 + 2u &&
                            jit_reg_is_dead_at(canon, codeLen, hasTry, p + 3u, ra)) {
                            movePc = p;
                            callPc = p + 1u;
                        } else {
                            ok = 0; break;
                        }
                    } else if (op == CH_OP_CALL_METHOD && rcc == 2u && argsReg == rbb + 2u) {
                        callPc = p;
                    } else {
                        ok = 0; break;
                    }
                } else if (ra == argsReg && jit_insn_kills_reg(w, argsReg, hasTry)) {
                    ok = 0; break;
                }
                p += jit_insn_words(w);
            }
            if (ok && useCount == 1u && callPc != 0xFFFFFFFFu) {
                jc.lazyArgsActive = 1;
                jc.lazyArgsReg = (uint8_t)argsReg;
                jc.lazyArgsDefPc = defPc;
                jc.lazyArgsMovePc = movePc;
                jc.lazyArgsCallPc = callPc;
            }
        }
        /* Virtual read-only `arguments` (arguments.length + arguments[i], zero heap allocation!):
         * Active when `arguments` (and single-def MOVE aliases) are only ever read by GET_LENGTH / GET_ELEM. */
        if (!jc.lazyArgsActive && defPc != 0xFFFFFFFFu) {
            uint8_t writeCnt[256];
            memset(writeCnt, 0, sizeof(writeCnt));
            for (uint32_t p = 0; p < codeLen; ) {
                uint32_t w = canon[p];
                uint32_t op = w & 0xFFu;
                uint32_t ra = (w >> 8) & 0xFFu;
                if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
                    op != CH_OP_SET_PROP && op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
                    op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH &&
                    op != CH_OP_RET && op != CH_OP_THROW && op != CH_OP_ENTER_TRY && op != CH_OP_LEAVE_TRY &&
                    op != CH_OP_SET_PROTO) {
                    if (writeCnt[ra] < 255u) writeCnt[ra]++;
                }
                p += jit_insn_words(w);
            }
            if (writeCnt[argsReg] == 1u) {
                uint64_t am[4] = {0, 0, 0, 0};
                am[argsReg >> 6] |= (UINT64_C(1) << (argsReg & 63u));
                /* Propagate MOVE aliases (e.g. `var a = arguments;`, allowing a single hoisted LOAD_IMM undefined before MOVE!) */
                int changed = 1;
                while (changed) {
                    changed = 0;
                    for (uint32_t p = defPc + 1u; p < codeLen; ) {
                        uint32_t w = canon[p];
                        uint32_t op = w & 0xFFu;
                        uint32_t ra = (w >> 8) & 0xFFu;
                        uint32_t rbb = (w >> 16) & 0xFFu;
                        if (op == CH_OP_MOVE && ((am[rbb >> 6] >> (rbb & 63u)) & 1u) != 0u &&
                            ((am[ra >> 6] >> (ra & 63u)) & 1u) == 0u) {
                            int aliasOk = (writeCnt[ra] == 1u);
                            if (!aliasOk && writeCnt[ra] == 2u) {
                                /* Check if the only prior write to ra is a hoisted LOAD_IMM ra, 0 (undefined)
                                 * with no jump target and no read of ra before this MOVE! */
                                int sawLoadUndef = 0, bad = 0;
                                for (uint32_t q = 0; q < p && !bad; ) {
                                    if (isTarget[q]) { bad = 1; break; }
                                    uint32_t qw = canon[q];
                                    uint32_t qop = qw & 0xFFu;
                                    uint32_t qa = (qw >> 8) & 0xFFu;
                                    uint32_t qb = (qw >> 16) & 0xFFu;
                                    if (jit_insn_reads_reg(qw, ra)) { bad = 1; break; }
                                    if (qa == ra && qop == CH_OP_LOAD_IMM && qb == 0u) {
                                        sawLoadUndef++;
                                    } else if (qa == ra && qop != CH_OP_NOP && qop != CH_OP_JMP &&
                                               qop != CH_OP_JMP_FALSE && qop != CH_OP_JMP_TRUE &&
                                               qop != CH_OP_SET_PROP && qop != CH_OP_SET_ELEM &&
                                               qop != CH_OP_SET_GLOBAL && qop != CH_OP_STORE_CELL &&
                                               qop != CH_OP_SET_CL_UPVAL && qop != CH_OP_ARRAY_PUSH &&
                                               qop != CH_OP_RET && qop != CH_OP_THROW &&
                                               qop != CH_OP_ENTER_TRY && qop != CH_OP_LEAVE_TRY &&
                                               qop != CH_OP_SET_PROTO) {
                                        bad = 1; break;
                                    }
                                    q += jit_insn_words(qw);
                                }
                                if (!bad && sawLoadUndef == 1 && !isTarget[p]) aliasOk = 1;
                            }
                            if (aliasOk) {
                                am[ra >> 6] |= (UINT64_C(1) << (ra & 63u));
                                changed = 1;
                            }
                        }
                        p += jit_insn_words(w);
                    }
                }
                int vOk = 1;
                uint32_t vUses = 0;
                for (uint32_t p = 0; p < codeLen && vOk; ) {
                    uint32_t w = canon[p];
                    uint32_t op = w & 0xFFu;
                    uint32_t ra = (w >> 8) & 0xFFu;
                    uint32_t rbb = (w >> 16) & 0xFFu;
                    uint32_t rcc = (w >> 24) & 0xFFu;
                    if (p != defPc) {
                        for (uint32_t r = 0; r < 256u; r++) {
                            if (((am[r >> 6] >> (r & 63u)) & 1u) == 0u) continue;
                            if (!jit_insn_reads_reg(w, r)) continue;
                            if (op == CH_OP_MOVE && rbb == r && ((am[ra >> 6] >> (ra & 63u)) & 1u) != 0u) {
                                /* alias move */
                            } else if (op == CH_OP_GET_LENGTH && rbb == r &&
                                       ((am[ra >> 6] >> (ra & 63u)) & 1u) == 0u) {
                                vUses++;
                            } else if (op == CH_OP_GET_ELEM && rbb == r && rcc != r &&
                                       ((am[ra >> 6] >> (ra & 63u)) & 1u) == 0u &&
                                       ((am[rcc >> 6] >> (rcc & 63u)) & 1u) == 0u) {
                                vUses++;
                            } else {
                                vOk = 0; break;
                            }
                        }
                    }
                    p += jit_insn_words(w);
                }
                /* Ensure no promoted numeric loop body reads any virtual arguments register */
                for (uint32_t li = 0; li < numLoops && vOk; li++) {
                    for (uint32_t p = loops[li].hdrPc; p <= loops[li].backPc && vOk; ) {
                        uint32_t w = canon[p];
                        uint32_t op = w & 0xFFu;
                        for (uint32_t r = 0; r < 256u; r++) {
                            if (((am[r >> 6] >> (r & 63u)) & 1u) != 0u && jit_insn_reads_reg(w, r)) {
                                vOk = 0; break;
                            }
                        }
                        p += jit_insn_words(w);
                    }
                }
                if (vOk && vUses > 0u) {
                    jc.virtArgsActive = 1;
                    jc.virtArgsReg = (uint8_t)argsReg;
                    jc.virtArgsDefPc = defPc;
                    for (uint32_t i = 0; i < 4u; i++) jc.virtArgsMask[i] = am[i];
                }
            }
        }
    }
    /* Frame size for fastEntry (16-byte aligned; ZERO callee-saved FP regs!):
     *   !(hasLoopOpt||hasBbObjCache): 80 bytes ([0..15]=x29,30; [16..31]=x20,22; [32..39]=x25; [48..63]=scratch)
     *    (hasLoopOpt||hasBbObjCache): 96 bytes ([0..47]=same;   [48..63]=x21,24; [64..79]=scratch) */
    if (jc.hasLoopOpt || jc.hasBbObjCache) {
        jc.frameBytes = 96u;
        jc.scratch0Off = 64u;
    } else {
        jc.frameBytes = 80u;
        jc.scratch0Off = 48u;
    }
    if (jc.hasInlineLeaf) {
        jc.inlineBaseOff = jc.scratch0Off + 16u;
        jc.frameBytes = jc.inlineBaseOff + (jc.hasNestedInlineLeaf ? 320u : 160u); /* <= 400 bytes, fits in STP/LDP! */
    }
    jc.arrStackOff = 0u;

    if (!jc.pcOff || !genericPcOff || jc.mainB.oom || jc.coldB.oom) {
        free(canon); free(isTarget); free(jc.pcOff); free(genericPcOff);
        jb_free(&jc.mainB); jb_free(&jc.coldB);
        return 0;
    }
    jst->compileDepth++;
    for (uint32_t i = 0; i <= codeLen; i++) {
        jc.pcOff[i] = 0xFFFFFFFFu;
        genericPcOff[i] = 0xFFFFFFFFu;
    }

    /* --- Cold Shared Epilogue (fastEntry return: w0=status, x1=retVal) --- */
    jc.retEpilColdIdx = jc.coldB.len;
    if (jc.hasLoopOpt || jc.hasBbObjCache) {
        e_ldp_off(&jc.coldB, 21, 24, R_SP, 48);
    }
    if (jc.usesConsts) {
        e_ldr64(&jc.coldB, 25, R_SP, 32);
    }
    e_ldp_off(&jc.coldB, 20, 22, R_SP, 16);
    e_ldp_post(&jc.coldB, 29, 30, R_SP, (int32_t)jc.frameBytes);
    e_ret(&jc.coldB);

    /* Unwind stub for try/catch */
    uint32_t *catchTable = NULL;
    uint32_t unwindTableImmFix = 0;
    if (hasTry) {
        catchTable = (uint32_t *)ch_jit_alloc_data(jst, (size_t)codeLen * 4u);
        if (!catchTable) {
            jst->compileDepth--;
            free(canon); free(isTarget); free(jc.pcOff); free(genericPcOff);
            jb_free(&jc.mainB); jb_free(&jc.coldB);
            return 0;
        }
        memset(catchTable, 0, (size_t)codeLen * 4u);
        jc.unwindColdIdx = jc.coldB.len;
        e_ldr8(&jc.coldB, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
        uint32_t brHasCatch = e_cbnz32_raw(&jc.coldB, 9, 0);
        e_movz32(&jc.coldB, 0, CH_DISPATCH_THROW, 0);
        uint32_t brNoCatch = e_b_raw(&jc.coldB, 0);
        jc_add_fixup(&jc, 1, brNoCatch, FIX_B26, TGT_RET_EPIL, 0);

        patch_b19_local(&jc.coldB, brHasCatch, jc.coldB.len);
        e_sub32_imm(&jc.coldB, 9, 9, 1);
        e_str8(&jc.coldB, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
        _Static_assert(sizeof(ChCallFrame) == 64u && CH_MAX_TRY_DEPTH * sizeof(ChTryHandler) == 256u,
                       "JIT tryStack offset assumes 64B ChCallFrame and 256B per-frame tryStack");
        e_ldr64(&jc.coldB, 10, R_VM, (uint32_t)offsetof(ChVmState, frames));
        e_sub64_reg(&jc.coldB, 10, R_FP, 10);
        e_lsl64_2(&jc.coldB, 10, 10);
        e_ldr64(&jc.coldB, 11, R_VM, (uint32_t)offsetof(ChVmState, tryStacks));
        e_add64_reg(&jc.coldB, 10, 11, 10);
        e_add64_uxtw(&jc.coldB, 10, 10, 9, 3);
        e_ldr32(&jc.coldB, 11, 10, (uint32_t)offsetof(ChTryHandler, catchPc));
        e_ldr8(&jc.coldB, 12, 10, (uint32_t)offsetof(ChTryHandler, excReg));
        e_ldr64(&jc.coldB, 13, R_VM, (uint32_t)offsetof(ChVmState, exception));
        e_str64_idx(&jc.coldB, 13, R_REGS, 12);
        e_str64(&jc.coldB, R_UNDEF, R_VM, (uint32_t)offsetof(ChVmState, exception));
        e_imm64(&jc.coldB, 14, (uint64_t)(uintptr_t)catchTable);
        e_ldr32_idx(&jc.coldB, 11, 14, 11);
        unwindTableImmFix = jc.coldB.len;
        e_movz64(&jc.coldB, 14, 0, 0);
        e_movk64(&jc.coldB, 14, 0, 1);
        e_movk64(&jc.coldB, 14, 0, 2);
        e_movk64(&jc.coldB, 14, 0, 3);
        e_add64_uxtw(&jc.coldB, 14, 14, 11, 0);
        e_br(&jc.coldB, 14);
    }

    /* --- Entry 0: Public ChAotFn Wrapper (0 .. CH_JIT_FAST_ENTRY_WORDS-1) --- */
    JitBuf *b = &jc.mainB;
    e_stp_pre(b, 29, 30, R_SP, -112);
    e_mov64(b, 29, R_SP);
    e_stp_off(b, 19, 20, R_SP, 16);
    e_stp_off(b, 21, 22, R_SP, 32);
    e_stp_off(b, 23, 24, R_SP, 48);
    e_stp_off(b, 25, 26, R_SP, 64);
    e_stp_off(b, 27, 28, R_SP, 80);

    e_mov64(b, R_VM, 0);
    e_mov64(b, 21, 2); /* outRet */
    e_ldr64(b, R_CAGE, R_VM, (uint32_t)offsetof(ChVmState, cageBase));
    e_movz64(b, R_TAGBASE, 0xFFF9u, 3);
    e_imm64(b, R_HELPERS, (uint64_t)(uintptr_t)&g_jit_helpers);
    e_imm64(b, R_UNDEF, CH_ETAG_UNDEFINED);

    e_mov64(b, 0, 1); /* x0 = fp */
    e_ldr64(b, 1, 0, (uint32_t)offsetof(ChCallFrame, regs)); /* x1 = regs */
    uint32_t blFastIdx = e_bl_raw(b, 0);
    uint32_t brSkipStore = e_cbnz32_raw(b, 0, 0);
    e_str64(b, 1, 21, 0); /* *outRet = x1 */
    patch_b19_local(b, brSkipStore, b->len);

    e_ldp_off(b, 27, 28, R_SP, 80);
    e_ldp_off(b, 25, 26, R_SP, 64);
    e_ldp_off(b, 23, 24, R_SP, 48);
    e_ldp_off(b, 21, 22, R_SP, 32);
    e_ldp_off(b, 19, 20, R_SP, 16);
    e_ldp_post(b, 29, 30, R_SP, 112);
    e_ret(b);

    if (b->len > CH_JIT_FAST_ENTRY_WORDS) {
        /* Should never happen (wrapper is ~29 words <= 32) */
        jc.fail = 1;
    }
    while (b->len < CH_JIT_FAST_ENTRY_WORDS) e_nop(b);
    patch_b26_local(b, blFastIdx, CH_JIT_FAST_ENTRY_WORDS);

    /* --- Entry 1: fastEntry (x0 = fp, x1 = regs; returns w0 = status, x1 = retVal) --- */
    e_stp_pre(b, 29, 30, R_SP, -(int32_t)jc.frameBytes);
    e_mov64(b, 29, R_SP);
    e_stp_off(b, 20, 22, R_SP, 16);
    if (jc.usesConsts) {
        e_str64(b, 25, R_SP, 32);
    }
    if (jc.hasLoopOpt || jc.hasBbObjCache) {
        e_stp_off(b, 21, 24, R_SP, 48);
    }
    e_mov64(b, R_FP, 0);
    e_mov64(b, R_REGS, 1);
    if (jc.usesConsts) {
        e_imm64(b, R_CONSTS, (uint64_t)(uintptr_t)fm->consts);
    }

    /* Profiler/debugger check -> delegate cleanly to interpreter */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, debugFlags));
    e_tst32_0x03(b, 9);
    uint32_t dbgCold = jc.coldB.len;
    uint32_t brDbg = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(&jc, 0, brDbg, FIX_BC19, TGT_COLD, dbgCold);
    e_mov64(&jc.coldB, 0, R_VM);
    e_mov64(&jc.coldB, 1, R_FP);
    e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, dispatchInterpreted));
    e_ldr64(&jc.coldB, 1, R_SP, jc.scratch0Off);
    uint32_t brDbgRet = e_b_raw(&jc.coldB, 0);
    jc_add_fixup(&jc, 1, brDbgRet, FIX_B26, TGT_RET_EPIL, 0);

    jit_emit_backedge_fuel(&jc, b);

    /* Track cold->generic bailout fixups from promoted loops */
    uint32_t genericFixups[512]; /* pairs: (coldWordIdx, targetPc) */
    uint32_t genericFixCount = 0;

    /* --- Main Instruction Loop --- */
    if (jc.hasBbObjCache) {
        jc.mainB.zeroX21OnHelper = 1u;
        jc.coldB.zeroX21OnHelper = 1u;
    }
    kn_clear_all(&jc);
    reg_global_clear_all(&jc);
    reg_peek_clear_all(&jc);
    bb_clear_all(&jc);
    uint32_t pc = 0;
    while (pc < codeLen && !jc.fail && !jc.mainB.oom && !jc.coldB.oom) {
        if (isTarget[pc]) {
            kn_clear_all(&jc); reg_global_clear_all(&jc); reg_peek_clear_all(&jc); bb_clear_all(&jc);
        }
        jc.pcOff[pc] = b->len;

        /* If this PC is the header of a promoted numeric loop, emit preheader + spec body FIRST! */
        for (uint32_t li = 0; li < numLoops; li++) {
            if (loops[li].hdrPc == pc) {
                jc.mainB.zeroX21OnHelper = 0u;
                jc.coldB.zeroX21OnHelper = 0u;
                if (loops[li].isIntLoop) {
                    jit_emit_int_loop(&jc, b, &loops[li], fm, canon, isTarget, genericFixups, &genericFixCount);
                } else {
                    jit_emit_promoted_loop(&jc, b, &loops[li], fm, canon, isTarget, genericFixups, &genericFixCount);
                }
                if (jc.hasBbObjCache) {
                    jc.mainB.zeroX21OnHelper = 1u;
                    jc.coldB.zeroX21OnHelper = 1u;
                }
                kn_clear_all(&jc);
                reg_global_clear_all(&jc);
                reg_peek_clear_all(&jc);
                bb_clear_all(&jc);
                break;
            }
        }
        genericPcOff[pc] = b->len;

        const uint32_t w = canon[pc];
        const uint32_t op = w & 0xFFu;
        const uint32_t a = (w >> 8) & 0xFFu;
        const uint32_t rb = (w >> 16) & 0xFFu;
        const uint32_t rc = (w >> 24) & 0xFFu;
        const uint32_t bx = w >> 16;
        const int32_t sbx = (int32_t)(int16_t)(w >> 16);
        if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
            op != CH_OP_SET_PROP && op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
            op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH &&
            op != CH_OP_MOVE && op != CH_OP_GET_GLOBAL && op != CH_OP_CALL_METHOD) {
            jc.regGlobalIc[a] = -1;
            if (op != CH_OP_GET_PROP && op != CH_OP_CONSTRUCT && op != CH_OP_CALL) {
                jc.regPeekValid[a] = 0u;
            }
        }
        if (op != CH_OP_NOP && op != CH_OP_JMP && op != CH_OP_JMP_FALSE && op != CH_OP_JMP_TRUE &&
            op != CH_OP_SET_PROP && op != CH_OP_SET_ELEM && op != CH_OP_SET_GLOBAL &&
            op != CH_OP_STORE_CELL && op != CH_OP_SET_CL_UPVAL && op != CH_OP_ARRAY_PUSH &&
            op != CH_OP_RET && op != CH_OP_THROW && op != CH_OP_ENTER_TRY && op != CH_OP_LEAVE_TRY &&
            op != CH_OP_SET_PROTO && op != CH_OP_MOVE && op != CH_OP_LOAD_THIS &&
            op != CH_OP_GET_PROP && op != CH_OP_CALL_METHOD) {
            bb_kill_reg(&jc, a);
        }
        if (op == CH_OP_MOVE) {
            jc.regGlobalIc[a] = jc.regGlobalIc[rb];
            jc.regPeekValid[a] = jc.regPeekValid[rb];
            jc.regPeekSv[a] = jc.regPeekSv[rb];
            bb_move_reg(&jc, a, rb);
        }

        /* Peephole 1: LOAD_INT k + binary/compare */
        if (op == CH_OP_LOAD_INT && pc + 1u < codeLen && !isTarget[pc + 1u]) {
            const uint32_t w2 = canon[pc + 1u];
            const uint32_t op2 = w2 & 0xFFu;
            const uint32_t a2 = (w2 >> 8) & 0xFFu;
            const uint32_t b2 = (w2 >> 16) & 0xFFu;
            const uint32_t c2 = (w2 >> 24) & 0xFFu;
            if (c2 == a && b2 != a) {
                if (op2 >= CH_OP_LT && op2 <= CH_OP_STRICT_NEQ &&
                    pc + 2u < codeLen && !isTarget[pc + 2u] &&
                    ((canon[pc + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[pc + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                    ((canon[pc + 2u] >> 8) & 0xFFu) == a2 &&
                    jit_cmp_jmp_dead(canon, codeLen, hasTry, pc + 2u, a2) &&
                    (a2 == a || jit_reg_is_dead_at(canon, codeLen, hasTry, pc + 2u, a))) {
                    const uint32_t w3 = canon[pc + 2u];
                    const uint32_t jmpOp = w3 & 0xFFu;
                    const int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                    const uint32_t targetPc = (uint32_t)((int32_t)(pc + 2u) + 1 + jSbx);
                    double immD = (double)sbx;
                    uint64_t immBits = 0; memcpy(&immBits, &immD, 8);

                    uint32_t coldIdx = jc.coldB.len;
                    uint32_t brColdFall = 0;
                    int skipCheck = kn_get(&jc, b2);
                    if (!skipCheck) {
                        e_mov64(&jc.coldB, 0, R_VM);
                        e_imm32(&jc.coldB, 1, op2);
                        e_load_reg(&jc.coldB, 2, b2);
                        e_imm64(&jc.coldB, 3, immBits);
                        e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                        e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opCompare));
                        e_check_status_cold(&jc, &jc.coldB, 1);
                        e_ldr64(&jc.coldB, 9, R_SP, jc.scratch0Off);
                        e_imm64(&jc.coldB, 10, (jmpOp == CH_OP_JMP_FALSE) ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                        e_cmp64(&jc.coldB, 9, 10);
                        uint32_t brColdTake = e_bcond_raw(&jc.coldB, A64_EQ, 0);
                        brColdFall = e_b_raw(&jc.coldB, 0);
                        patch_b19_local(&jc.coldB, brColdTake, jc.coldB.len);
                        uint32_t brColdTgt = e_b_raw(&jc.coldB, 0);
                        jc_add_fixup(&jc, 1, brColdTgt, FIX_B26, TGT_PC, targetPc);
                    }

                    e_load_reg(b, 0, b2);
                    if (!skipCheck) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(&jc, 0, brSlow, FIX_BC19, TGT_COLD, coldIdx);
                        kn_set(&jc, b2);
                    }
                    e_fmov_d_x(b, 0, 0);
                    if (sbx == 0) {
                        e_fcmp0(b, 0);
                    } else {
                        e_imm64(b, 1, immBits);
                        e_fmov_d_x(b, 1, 1);
                        e_fcmp(b, 0, 1);
                    }
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op2) : jit_fcmp_true_cond(op2);
                    if (jSbx < 0) {
                        uint32_t brSkip = e_bcond_raw(b, cond ^ 1u, 0);
                        jit_emit_backedge_fuel(&jc, b);
                        uint32_t brBack = e_b_raw(b, 0);
                        /* Generic loop backedge stays in generic body! */
                        if (genericPcOff[targetPc] != 0xFFFFFFFFu) {
                            patch_b26_local(b, brBack, genericPcOff[targetPc]);
                        } else {
                            jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
                        }
                        patch_b19_local(b, brSkip, b->len);
                    } else {
                        uint32_t brJmp = e_bcond_raw(b, cond, 0);
                        jc_add_fixup(&jc, 0, brJmp, FIX_BC19, TGT_PC, targetPc);
                    }
                    if (!skipCheck) jc_add_fixup(&jc, 1, brColdFall, FIX_B26, TGT_MAIN, b->len);
                    jc.regGlobalIc[a2] = -1;
                    jc.regPeekValid[a2] = 0u;
                    bb_kill_reg(&jc, a2);
                    pc += 3u;
                    continue;
                }
                if ((op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                    (a2 == a || jit_reg_is_dead_at(canon, codeLen, hasTry, pc + 2u, a))) {
                    double immD = (double)sbx;
                    uint64_t immBits = 0; memcpy(&immBits, &immD, 8);
                    int skipCheck = kn_get(&jc, b2);
                    uint32_t coldIdx = jc.coldB.len;
                    uint32_t brBack = 0;
                    if (!skipCheck) {
                        if (op2 == CH_OP_ADD) {
                            e_mov64(&jc.coldB, 0, R_VM);
                            e_load_reg(&jc.coldB, 1, b2);
                            e_imm64(&jc.coldB, 2, immBits);
                            e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                            e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opAdd));
                        } else {
                            e_mov64(&jc.coldB, 0, R_VM);
                            e_imm32(&jc.coldB, 1, op2);
                            e_load_reg(&jc.coldB, 2, b2);
                            e_imm64(&jc.coldB, 3, immBits);
                            e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                            e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opBinary));
                        }
                        e_check_status_cold(&jc, &jc.coldB, 1);
                        e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                        e_store_reg(&jc.coldB, 0, a2);
                        brBack = e_b_raw(&jc.coldB, 0);
                    }

                    e_load_reg(b, 0, b2);
                    if (!skipCheck) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(&jc, 0, brSlow, FIX_BC19, TGT_COLD, coldIdx);
                    }
                    e_fmov_d_x(b, 0, 0);
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL) {
                        if (sbx == 1) e_fmov_d_1(b, 1);
                        else { e_imm64(b, 1, immBits); e_fmov_d_x(b, 1, 1); }
                        if (op2 == CH_OP_ADD) e_fadd(b, 0, 0, 1);
                        else if (op2 == CH_OP_SUB) e_fsub(b, 0, 0, 1);
                        else e_fmul(b, 0, 0, 1);
                        e_fmov_x_d(b, 0, 0);
                    } else {
                        e_fjcvtzs(b, 9, 0);
                        uint32_t uimm = (uint32_t)(int32_t)sbx;
                        if (op2 == CH_OP_SHL) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_lsl32(b, 9, 9, sh);
                            e_scvtf_d_w(b, 0, 9);
                        } else if (op2 == CH_OP_SHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_asr32(b, 9, 9, sh);
                            e_scvtf_d_w(b, 0, 9);
                        } else if (op2 == CH_OP_USHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) { e_imm32(b, 10, sh); e_lsrv32(b, 9, 9, 10); }
                            e_ucvtf_d_w(b, 0, 9);
                        } else {
                            e_imm32(b, 10, uimm);
                            if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 9, 9, 10);
                            else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 9, 9, 10);
                            else e_eor32_reg(b, 9, 9, 10);
                            e_scvtf_d_w(b, 0, 9);
                        }
                        e_fmov_x_d(b, 0, 0);
                    }
                    e_store_reg(b, 0, a2);
                    if (!skipCheck) {
                        jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                        kn_clr(&jc, a2);
                    } else {
                        kn_set(&jc, a2);
                    }
                    jc.regGlobalIc[a2] = -1;
                    jc.regPeekValid[a2] = 0u;
                    bb_kill_reg(&jc, a2);
                    pc += 2u;
                    continue;
                }
            }
        }

        /* Peephole 1B: LOAD_IMM (undef/null/false/true) + EQ/NEQ/STRICT_EQ/STRICT_NEQ + JMP_FALSE/TRUE */
        if (op == CH_OP_LOAD_IMM && rb <= 3u && pc + 2u < codeLen && !isTarget[pc + 1u] && !isTarget[pc + 2u]) {
            const uint32_t w2 = canon[pc + 1u];
            const uint32_t op2 = w2 & 0xFFu;
            const uint32_t a2 = (w2 >> 8) & 0xFFu;
            const uint32_t b2 = (w2 >> 16) & 0xFFu;
            const uint32_t c2 = (w2 >> 24) & 0xFFu;
            int isStrictOp = (op2 == CH_OP_STRICT_EQ || op2 == CH_OP_STRICT_NEQ);
            int isLooseNull = (rb <= 1u && (op2 == CH_OP_EQ || op2 == CH_OP_NEQ));
            int matchOrder = ((c2 == a && b2 != a) || (b2 == a && c2 != a));
            if ((isStrictOp || isLooseNull) && matchOrder &&
                ((canon[pc + 2u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[pc + 2u] & 0xFFu) == CH_OP_JMP_TRUE) &&
                ((canon[pc + 2u] >> 8) & 0xFFu) == a2 &&
                jit_cmp_jmp_dead(canon, codeLen, hasTry, pc + 2u, a2) &&
                (a2 == a || jit_reg_is_dead_at(canon, codeLen, hasTry, pc + 2u, a))) {
                const uint32_t otherReg = (c2 == a) ? b2 : c2;
                const uint32_t w3 = canon[pc + 2u];
                const uint32_t jmpOp = w3 & 0xFFu;
                const int32_t jSbx = (int32_t)(int16_t)(w3 >> 16);
                const uint32_t targetPc = (uint32_t)((int32_t)(pc + 2u) + 1 + jSbx);
                int eqMeansTake = (op2 == CH_OP_EQ || op2 == CH_OP_STRICT_EQ)
                    ? (jmpOp == CH_OP_JMP_TRUE) : (jmpOp == CH_OP_JMP_FALSE);
                e_load_reg(b, 0, otherReg);
                if (isStrictOp) {
                    if (rb == 0u) e_cmp64(b, 0, R_UNDEF);
                    else {
                        uint64_t tag = (rb == 1u) ? CH_ETAG_NULL : (rb == 2u ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                        e_imm64(b, 9, tag);
                        e_cmp64(b, 0, 9);
                    }
                    uint32_t cond = eqMeansTake ? A64_EQ : A64_NE;
                    if (jSbx < 0) {
                        uint32_t brSkip = e_bcond_raw(b, cond ^ 1u, 0);
                        jit_emit_backedge_fuel(&jc, b);
                        uint32_t brBack = e_b_raw(b, 0);
                        if (genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brBack, genericPcOff[targetPc]);
                        else jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
                        patch_b19_local(b, brSkip, b->len);
                    } else {
                        uint32_t brJmp = e_bcond_raw(b, cond, 0);
                        jc_add_fixup(&jc, 0, brJmp, FIX_BC19, TGT_PC, targetPc);
                    }
                } else {
                    e_imm64(b, 9, CH_ETAG_NULL);
                    if (eqMeansTake) {
                        if (jSbx < 0) {
                            e_cmp64(b, 0, 9);
                            uint32_t brT1 = e_bcond_raw(b, A64_EQ, 0);
                            e_cmp64(b, 0, R_UNDEF);
                            uint32_t brSkip = e_bcond_raw(b, A64_NE, 0);
                            patch_b19_local(b, brT1, b->len);
                            jit_emit_backedge_fuel(&jc, b);
                            uint32_t brBack = e_b_raw(b, 0);
                            if (genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brBack, genericPcOff[targetPc]);
                            else jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
                            patch_b19_local(b, brSkip, b->len);
                        } else {
                            e_cmp64(b, 0, 9);
                            jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_EQ, 0), FIX_BC19, TGT_PC, targetPc);
                            e_cmp64(b, 0, R_UNDEF);
                            jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_EQ, 0), FIX_BC19, TGT_PC, targetPc);
                        }
                    } else {
                        e_cmp64(b, 0, 9);
                        uint32_t brF1 = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp64(b, 0, R_UNDEF);
                        uint32_t brF2 = e_bcond_raw(b, A64_EQ, 0);
                        if (jSbx < 0) jit_emit_backedge_fuel(&jc, b);
                        uint32_t brTake = e_b_raw(b, 0);
                        if (jSbx < 0 && genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brTake, genericPcOff[targetPc]);
                        else jc_add_fixup(&jc, 0, brTake, FIX_B26, TGT_PC, targetPc);
                        patch_b19_local(b, brF1, b->len);
                        patch_b19_local(b, brF2, b->len);
                    }
                }
                jc.regGlobalIc[a2] = -1;
                jc.regPeekValid[a2] = 0u;
                bb_kill_reg(&jc, a2);
                pc += 3u;
                continue;
            }
        }

        /* Peephole 2: (LT..STRICT_NEQ) + JMP_FALSE / JMP_TRUE */
        if (op >= CH_OP_LT && op <= CH_OP_STRICT_NEQ &&
            pc + 1u < codeLen && !isTarget[pc + 1u] &&
            ((canon[pc + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[pc + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
            ((canon[pc + 1u] >> 8) & 0xFFu) == a &&
            jit_cmp_jmp_dead(canon, codeLen, hasTry, pc + 1u, a)) {
            const uint32_t w2 = canon[pc + 1u];
            const uint32_t jmpOp = w2 & 0xFFu;
            const int32_t jSbx = (int32_t)(int16_t)(w2 >> 16);
            const uint32_t targetPc = (uint32_t)((int32_t)(pc + 1u) + 1 + jSbx);
            int bothKn = kn_get(&jc, rb) && kn_get(&jc, rc);

            uint32_t coldIdx = jc.coldB.len;
            uint32_t brColdFall = 0;
            if (!bothKn) {
                e_mov64(&jc.coldB, 0, R_VM);
                e_imm32(&jc.coldB, 1, op);
                e_load_reg(&jc.coldB, 2, rb);
                e_load_reg(&jc.coldB, 3, rc);
                e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opCompare));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 9, R_SP, jc.scratch0Off);
                e_imm64(&jc.coldB, 10, (jmpOp == CH_OP_JMP_FALSE) ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                e_cmp64(&jc.coldB, 9, 10);
                uint32_t brColdTake = e_bcond_raw(&jc.coldB, A64_EQ, 0);
                brColdFall = e_b_raw(&jc.coldB, 0);
                patch_b19_local(&jc.coldB, brColdTake, jc.coldB.len);
                uint32_t brColdTgt = e_b_raw(&jc.coldB, 0);
                jc_add_fixup(&jc, 1, brColdTgt, FIX_B26, TGT_PC, targetPc);
            }

            e_load_reg(b, 0, rb);
            e_load_reg(b, 1, rc);
            uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op) : jit_fcmp_true_cond(op);
            if (bothKn) {
                e_fmov_d_x(b, 0, 0);
                e_fmov_d_x(b, 1, 1);
                e_fcmp(b, 0, 1);
                if (jSbx < 0) {
                    uint32_t brSkip = e_bcond_raw(b, cond ^ 1u, 0);
                    jit_emit_backedge_fuel(&jc, b);
                    uint32_t brBack = e_b_raw(b, 0);
                    if (genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brBack, genericPcOff[targetPc]);
                    else jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
                    patch_b19_local(b, brSkip, b->len);
                } else {
                    uint32_t brJmp = e_bcond_raw(b, cond, 0);
                    jc_add_fixup(&jc, 0, brJmp, FIX_BC19, TGT_PC, targetPc);
                }
            } else if (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ || op == CH_OP_EQ || op == CH_OP_NEQ) {
                int isStrict = (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ);
                int eqMeansTake = (op == CH_OP_EQ || op == CH_OP_STRICT_EQ)
                    ? (jmpOp == CH_OP_JMP_TRUE)
                    : (jmpOp == CH_OP_JMP_FALSE);
                uint32_t eqBrs[8], neBrs[8], eqCnt = 0, neCnt = 0;
                e_emit_eq_test(&jc, b, isStrict, coldIdx, eqBrs, &eqCnt, neBrs, &neCnt);

                uint32_t takeBlk = b->len;
                if (eqMeansTake) {
                    for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], takeBlk);
                } else {
                    for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], takeBlk);
                }
                if (jSbx < 0) jit_emit_backedge_fuel(&jc, b);
                uint32_t brTake = e_b_raw(b, 0);
                if (jSbx < 0 && genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brTake, genericPcOff[targetPc]);
                else jc_add_fixup(&jc, 0, brTake, FIX_B26, TGT_PC, targetPc);

                uint32_t fallBlk = b->len;
                if (eqMeansTake) {
                    for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], fallBlk);
                } else {
                    for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], fallBlk);
                }
            } else {
                if (!kn_get(&jc, rb)) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                }
                if (!kn_get(&jc, rc)) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 0, 0);
                e_fmov_d_x(b, 1, 1);
                e_fcmp(b, 0, 1);
                if (jSbx < 0) {
                    uint32_t brSkip = e_bcond_raw(b, cond ^ 1u, 0);
                    jit_emit_backedge_fuel(&jc, b);
                    uint32_t brBack = e_b_raw(b, 0);
                    if (genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brBack, genericPcOff[targetPc]);
                    else jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
                    patch_b19_local(b, brSkip, b->len);
                } else {
                    uint32_t brJmp = e_bcond_raw(b, cond, 0);
                    jc_add_fixup(&jc, 0, brJmp, FIX_BC19, TGT_PC, targetPc);
                }
            }
            if (!bothKn) jc_add_fixup(&jc, 1, brColdFall, FIX_B26, TGT_MAIN, b->len);
            pc += 2u;
            continue;
        }

        /* Peephole 3: CH_OP_INSTANCEOF + JMP_FALSE / JMP_TRUE (zero boolean materialization!) */
        if (op == CH_OP_INSTANCEOF &&
            pc + 1u < codeLen && !isTarget[pc + 1u] &&
            ((canon[pc + 1u] & 0xFFu) == CH_OP_JMP_FALSE || (canon[pc + 1u] & 0xFFu) == CH_OP_JMP_TRUE) &&
            ((canon[pc + 1u] >> 8) & 0xFFu) == a &&
            jit_cmp_jmp_dead(canon, codeLen, hasTry, pc + 1u, a)) {
            const uint32_t w2 = canon[pc + 1u];
            const uint32_t jmpOp = w2 & 0xFFu;
            const int32_t jSbx = (int32_t)(int16_t)(w2 >> 16);
            const uint32_t targetPc = (uint32_t)((int32_t)(pc + 1u) + 1 + jSbx);
            int trueMeansTake = (jmpOp == CH_OP_JMP_TRUE);

            uint32_t coldIdx = jc.coldB.len;
            e_mov64(&jc.coldB, 0, R_VM);
            e_load_reg(&jc.coldB, 1, rb);
            e_load_reg(&jc.coldB, 2, rc);
            e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
            e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, instanceOf));
            e_check_status_cold(&jc, &jc.coldB, 1);
            e_ldr64(&jc.coldB, 9, R_SP, jc.scratch0Off);
            e_imm64(&jc.coldB, 10, trueMeansTake ? CH_ETAG_TRUE : CH_ETAG_FALSE);
            e_cmp64(&jc.coldB, 9, 10);
            uint32_t brColdTake = e_bcond_raw(&jc.coldB, A64_EQ, 0);
            uint32_t brColdFall = e_b_raw(&jc.coldB, 0);
            patch_b19_local(&jc.coldB, brColdTake, jc.coldB.len);
            uint32_t brColdTgt = e_b_raw(&jc.coldB, 0);
            jc_add_fixup(&jc, 1, brColdTgt, FIX_B26, TGT_PC, targetPc);

            e_load_reg(b, 0, rb);
            e_load_reg(b, 1, rc);
            uint32_t tBrs[4], fBrs[4], tCnt = 0, fCnt = 0;
            e_emit_instanceof_test(&jc, b, coldIdx, tBrs, &tCnt, fBrs, &fCnt);
            uint32_t takeBlk = b->len;
            if (trueMeansTake) { for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], takeBlk); }
            else { for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], takeBlk); }
            if (jSbx < 0) {
                jit_emit_backedge_fuel(&jc, b);
                uint32_t brBack = e_b_raw(b, 0);
                if (genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brBack, genericPcOff[targetPc]);
                else jc_add_fixup(&jc, 0, brBack, FIX_B26, TGT_PC, targetPc);
            } else {
                uint32_t brTake = e_b_raw(b, 0);
                jc_add_fixup(&jc, 0, brTake, FIX_B26, TGT_PC, targetPc);
            }
            uint32_t fallBlk = b->len;
            if (trueMeansTake) { for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fallBlk); }
            else { for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], fallBlk); }
            jc_add_fixup(&jc, 1, brColdFall, FIX_B26, TGT_MAIN, fallBlk);
            pc += 2u;
            continue;
        }

        switch (op) {
            case CH_OP_NOP: break;

            case CH_OP_LOAD_CONST:
                e_ldr64(b, 0, R_CONSTS, bx * 8u);
                e_store_reg(b, 0, a);
                kn_set(&jc, a);
                break;

            case CH_OP_LOAD_INT:
                if (sbx == 0) {
                    e_store_reg(b, R_ZR, a);
                } else {
                    double d = (double)sbx;
                    uint64_t bits = 0; memcpy(&bits, &d, 8);
                    e_imm64(b, 0, bits);
                    e_store_reg(b, 0, a);
                }
                kn_set(&jc, a);
                break;

            case CH_OP_LOAD_IMM:
                if (rb == 0u) {
                    e_store_reg(b, R_UNDEF, a);
                } else {
                    uint64_t tag = (rb == 1u) ? CH_ETAG_NULL
                                 : (rb == 2u) ? CH_ETAG_FALSE
                                 : (rb == 3u) ? CH_ETAG_TRUE
                                 : (rb == 4u) ? CH_ETAG_EMPTY
                                 : CH_ETAG_UNDEFINED;
                    e_imm64(b, 0, tag);
                    e_store_reg(b, 0, a);
                }
                kn_clr(&jc, a);
                break;

            case CH_OP_LOAD_STR: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, bx);
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, loadStr));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                if (fm->strPool != NULL && bx < fm->numStrings) {
                    e_imm64(b, 9, (uint64_t)(uintptr_t)(fm->strPool + bx));
                    e_ldr64(b, 0, 9, 0);
                    uint32_t brCold = e_cbz64_raw(b, 0, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_BC19, TGT_COLD, coldIdx);
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_MOVE:
                if (a != rb) {
                    e_load_reg(b, 0, rb);
                    e_store_reg(b, 0, a);
                    if (kn_get(&jc, rb)) kn_set(&jc, a); else kn_clr(&jc, a);
                }
                break;

            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: {
                int knB = kn_get(&jc, rb), knC = kn_get(&jc, rc);
                uint32_t coldIdx = jc.coldB.len;
                uint32_t brBack = 0;
                if (!knB || !knC) {
                    if (op == CH_OP_ADD) {
                        e_mov64(&jc.coldB, 0, R_VM);
                        e_load_reg(&jc.coldB, 1, rb);
                        e_load_reg(&jc.coldB, 2, rc);
                        e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                        e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opAdd));
                    } else {
                        e_mov64(&jc.coldB, 0, R_VM);
                        e_imm32(&jc.coldB, 1, op);
                        e_load_reg(&jc.coldB, 2, rb);
                        e_load_reg(&jc.coldB, 3, rc);
                        e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                        e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opBinary));
                    }
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    brBack = e_b_raw(&jc.coldB, 0);
                }
                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rc);
                if (!knB) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                }
                if (!knC) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 0, 0);
                e_fmov_d_x(b, 1, 1);
                if (op == CH_OP_ADD) e_fadd(b, 0, 0, 1);
                else if (op == CH_OP_SUB) e_fsub(b, 0, 0, 1);
                else if (op == CH_OP_MUL) e_fmul(b, 0, 0, 1);
                else e_fdiv(b, 0, 0, 1);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                if (!knB || !knC) {
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                    kn_clr(&jc, a);
                } else {
                    kn_set(&jc, a);
                }
                break;
            }

            case CH_OP_MOD:
                e_mov64(b, 0, R_VM);
                e_imm32(b, 1, CH_OP_MOD);
                e_load_reg(b, 2, rb);
                e_load_reg(b, 3, rc);
                e_add64_imm(b, 4, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, opBinary));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                break;

            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                int knB = kn_get(&jc, rb), knC = kn_get(&jc, rc);
                uint32_t coldIdx = jc.coldB.len;
                uint32_t brBack = 0;
                if (!knB || !knC) {
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_imm32(&jc.coldB, 1, op);
                    e_load_reg(&jc.coldB, 2, rb);
                    e_load_reg(&jc.coldB, 3, rc);
                    e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opBinary));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    brBack = e_b_raw(&jc.coldB, 0);
                }
                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rc);
                if (!knB) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                }
                if (!knC) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 0, 0);
                e_fmov_d_x(b, 1, 1);
                e_fjcvtzs(b, 9, 0);
                e_fjcvtzs(b, 10, 1);
                if (op == CH_OP_BIT_AND)      { e_and32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, 9, 9, 10); e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_SHL)     { e_lslv32(b, 9, 9, 10);    e_scvtf_d_w(b, 0, 9); }
                else if (op == CH_OP_SHR)     { e_asrv32(b, 9, 9, 10);    e_scvtf_d_w(b, 0, 9); }
                else                          { e_lsrv32(b, 9, 9, 10);    e_ucvtf_d_w(b, 0, 9); }
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                if (!knB || !knC) {
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                    kn_clr(&jc, a);
                } else {
                    kn_set(&jc, a);
                }
                break;
            }

            case CH_OP_NEG: case CH_OP_BIT_NOT: case CH_OP_INC_REG: case CH_OP_DEC_REG: {
                uint32_t srcReg = (op == CH_OP_INC_REG || op == CH_OP_DEC_REG) ? a : rb;
                int knS = kn_get(&jc, srcReg);
                uint32_t coldIdx = jc.coldB.len;
                uint32_t brBack = 0;
                if (!knS) {
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_imm32(&jc.coldB, 1, op);
                    e_load_reg(&jc.coldB, 2, srcReg);
                    e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opUnaryNum));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    brBack = e_b_raw(&jc.coldB, 0);
                }
                e_load_reg(b, 0, srcReg);
                if (!knS) {
                    e_cmp64(b, 0, R_TAGBASE);
                    uint32_t brSlow = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, brSlow, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 0, 0);
                if (op == CH_OP_NEG) {
                    e_fneg(b, 0, 0);
                    e_fcmp(b, 0, 0);
                    e_fmov_x_d(b, 0, 0);
                    uint32_t brNotNan = e_bcond_raw(b, A64_VC, 0);
                    e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                    patch_b19_local(b, brNotNan, b->len);
                } else if (op == CH_OP_BIT_NOT) {
                    e_fjcvtzs(b, 9, 0);
                    e_mvn32(b, 9, 9);
                    e_scvtf_d_w(b, 0, 9);
                    e_fmov_x_d(b, 0, 0);
                } else if (op == CH_OP_INC_REG) {
                    e_fmov_d_1(b, 1);
                    e_fadd(b, 0, 0, 1);
                    e_fmov_x_d(b, 0, 0);
                } else {
                    e_fmov_d_1(b, 1);
                    e_fsub(b, 0, 0, 1);
                    e_fmov_x_d(b, 0, 0);
                }
                e_store_reg(b, 0, a);
                if (!knS) {
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                    kn_clr(&jc, a);
                } else {
                    kn_set(&jc, a);
                }
                break;
            }

            case CH_OP_NOT: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, rb);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, toBool));
                e_imm64(&jc.coldB, 9, CH_ETAG_FALSE);
                e_imm64(&jc.coldB, 10, CH_ETAG_TRUE);
                e_cmp32_imm(&jc.coldB, 0, 0);
                e_csel64(&jc.coldB, 0, 10, 9, A64_EQ);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, rb);
                uint32_t tBrs[8], fBrs[8], tCnt = 0, fCnt = 0;
                e_emit_truthy_test(&jc, b, coldIdx, tBrs, &tCnt, fBrs, &fCnt);
                uint32_t tBlk = b->len;
                for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], tBlk);
                e_imm64(b, 0, CH_ETAG_FALSE);
                e_store_reg(b, 0, a);
                uint32_t brDone = e_b_raw(b, 0);
                uint32_t fBlk = b->len;
                for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fBlk);
                e_imm64(b, 0, CH_ETAG_TRUE);
                e_store_reg(b, 0, a);
                patch_b26_local(b, brDone, b->len);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                int knB = kn_get(&jc, rb), knC = kn_get(&jc, rc);
                uint32_t coldIdx = jc.coldB.len;
                uint32_t brBack = 0;
                if (!knB || !knC) {
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_imm32(&jc.coldB, 1, op);
                    e_load_reg(&jc.coldB, 2, rb);
                    e_load_reg(&jc.coldB, 3, rc);
                    e_add64_imm(&jc.coldB, 4, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, opCompare));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    brBack = e_b_raw(&jc.coldB, 0);
                }
                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rc);
                if ((!knB || !knC) && (op == CH_OP_EQ || op == CH_OP_NEQ || op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ)) {
                    int isStrict = (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ);
                    int eqIsTrue = (op == CH_OP_EQ || op == CH_OP_STRICT_EQ);
                    uint32_t eqBrs[8], neBrs[8], eqCnt = 0, neCnt = 0;
                    e_emit_eq_test(&jc, b, isStrict, coldIdx, eqBrs, &eqCnt, neBrs, &neCnt);
                    uint32_t eqBlk = b->len;
                    for (uint32_t k = 0; k < eqCnt; k++) patch_b26_local(b, eqBrs[k], eqBlk);
                    e_imm64(b, 0, eqIsTrue ? CH_ETAG_TRUE : CH_ETAG_FALSE);
                    e_store_reg(b, 0, a);
                    uint32_t brDone = e_b_raw(b, 0);
                    uint32_t neBlk = b->len;
                    for (uint32_t k = 0; k < neCnt; k++) patch_b26_local(b, neBrs[k], neBlk);
                    e_imm64(b, 0, eqIsTrue ? CH_ETAG_FALSE : CH_ETAG_TRUE);
                    e_store_reg(b, 0, a);
                    patch_b26_local(b, brDone, b->len);
                } else {
                    if (!knB) {
                        e_cmp64(b, 0, R_TAGBASE);
                        uint32_t br1 = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                    }
                    if (!knC) {
                        e_cmp64(b, 1, R_TAGBASE);
                        uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                        jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                    }
                    e_fmov_d_x(b, 0, 0);
                    e_fmov_d_x(b, 1, 1);
                    e_fcmp(b, 0, 1);
                    e_imm64(b, 9, CH_ETAG_TRUE);
                    e_imm64(b, 10, CH_ETAG_FALSE);
                    e_csel64(b, 0, 9, 10, jit_fcmp_true_cond(op));
                    e_store_reg(b, 0, a);
                }
                if (!knB || !knC) jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_JMP: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                if (sbx < 0) jit_emit_backedge_fuel(&jc, b);
                uint32_t br = e_b_raw(b, 0);
                if (sbx < 0 && genericPcOff[targetPc] != 0xFFFFFFFFu) {
                    patch_b26_local(b, br, genericPcOff[targetPc]);
                } else {
                    jc_add_fixup(&jc, 0, br, FIX_B26, TGT_PC, targetPc);
                }
                kn_clear_all(&jc);
                bb_clear_all(&jc);
                break;
            }

            case CH_OP_JMP_FALSE:
            case CH_OP_JMP_TRUE: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                int jumpOnTrue = (op == CH_OP_JMP_TRUE);
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, a);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, toBool));
                uint32_t brColdTake = jumpOnTrue
                    ? e_cbnz32_raw(&jc.coldB, 0, 0)
                    : e_cbz32_raw(&jc.coldB, 0, 0);
                uint32_t brColdFall = e_b_raw(&jc.coldB, 0);
                patch_b19_local(&jc.coldB, brColdTake, jc.coldB.len);
                uint32_t brColdTgt = e_b_raw(&jc.coldB, 0);
                jc_add_fixup(&jc, 1, brColdTgt, FIX_B26, TGT_PC, targetPc);

                e_load_reg(b, 0, a);
                uint32_t tBrs[8], fBrs[8], tCnt = 0, fCnt = 0;
                e_emit_truthy_test(&jc, b, coldIdx, tBrs, &tCnt, fBrs, &fCnt);

                uint32_t takeBlk = b->len;
                if (jumpOnTrue) {
                    for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], takeBlk);
                } else {
                    for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], takeBlk);
                }
                if (sbx < 0) jit_emit_backedge_fuel(&jc, b);
                uint32_t brTake = e_b_raw(b, 0);
                if (sbx < 0 && genericPcOff[targetPc] != 0xFFFFFFFFu) patch_b26_local(b, brTake, genericPcOff[targetPc]);
                else jc_add_fixup(&jc, 0, brTake, FIX_B26, TGT_PC, targetPc);

                uint32_t fallBlk = b->len;
                if (jumpOnTrue) {
                    for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fallBlk);
                } else {
                    for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], fallBlk);
                }
                jc_add_fixup(&jc, 1, brColdFall, FIX_B26, TGT_MAIN, fallBlk);
                break;
            }

            case CH_OP_NEW_OBJECT: {
                uint32_t cap = (rb == 0u) ? 4u : (rb < 2u ? 2u : rb);
                uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_imm32(&jc.coldB, 1, rb);
                e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, newObject));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                if (cap <= 16u) {
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    uint32_t brStress = e_cbnz32_raw(b, 9, 0);
                    jc_add_fixup(&jc, 0, brStress, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 0, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add32_imm(b, 9, 0, objSize);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9, 10);
                    uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
                    jc_add_fixup(&jc, 0, brOom, FIX_BC19, TGT_COLD, coldIdx);
                    e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                    uint64_t hdrWord = (uint64_t)CH_CELL_OBJECT | ((uint64_t)cap << 16);
                    e_imm64(b, 11, hdrWord);
                    e_str64(b, 11, 10, 0);
                    e_str32(b, R_ZR, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, objectProto));
                    e_str32(b, 11, 10, (uint32_t)offsetof(ChObjectCell, proto));
                    uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                    e_imm64(b, 11, undef2);
                    for (uint32_t s = 0; s < cap; s += 2u) {
                        e_str64(b, 11, 10, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                    }
                    e_mov32(b, 0, 0);
                    e_movk64(b, 0, 0xFFFEu, 3);
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_NEW_ARRAY: {
                /* Inline nursery bump alloc for small arrays (cap = max(rb, 4), rb <= 8) */
                uint32_t cap = rb < 4u ? 4u : rb;
                uint32_t arrSize = (uint32_t)sizeof(ChArrayCell); /* 16 */
                uint32_t storSize = (rc == CH_ELEM_PACKED_DOUBLE)
                    ? (uint32_t)(sizeof(ChDoubleArrayCell) + (size_t)cap * 8u)
                    : (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
                uint32_t totalSize = arrSize + storSize;
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_imm32(&jc.coldB, 1, rb);
                e_imm32(&jc.coldB, 2, rc);
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, newArray));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                if (rb <= 16u && (rc == CH_ELEM_PACKED_DOUBLE || rc == CH_ELEM_PACKED_SV)) {
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    uint32_t brStress = e_cbnz32_raw(b, 9, 0);
                    jc_add_fixup(&jc, 0, brStress, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 0, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr)); /* arrOff */
                    e_add32_imm(b, 9, 0, totalSize);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9, 10);
                    uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
                    jc_add_fixup(&jc, 0, brOom, FIX_BC19, TGT_COLD, coldIdx);
                    e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));

                    e_add64_uxtw(b, 10, R_CAGE, 0, 0); /* arrPtr */
                    e_add32_imm(b, 12, 0, arrSize);    /* storOff */
                    /* ChArrayCell: kind=CH_CELL_ARRAY(5), flags=0, aux=rc, extra=0 (starts empty; PUSH/init fills) ->
                     * Wait: CH_OP_NEW_ARRAY with len=rb creates an array with length=0 and capacity=max(rb,4)!
                     * Let's match ch_new_array_fast: header.extra = 0 (len starts 0), stor.len = 0, stor.extra = cap! */
                    uint64_t arrHdr = (uint64_t)CH_CELL_ARRAY | ((uint64_t)rc << 16);
                    e_imm64(b, 11, arrHdr);
                    e_str64(b, 11, 10, 0);
                    e_str32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                    e_str32(b, 11, 10, (uint32_t)offsetof(ChArrayCell, proto));

                    /* Storage cell at arrPtr + 16 */
                    uint32_t storKind = (rc == CH_ELEM_PACKED_DOUBLE) ? CH_CELL_DOUBLE_ARRAY : CH_CELL_SV_ARRAY;
                    uint64_t storHdr = (uint64_t)storKind | ((uint64_t)cap << 32);
                    e_imm64(b, 11, storHdr);
                    e_str64(b, 11, 10, arrSize);
                    /* stor.len = 0, stor.pad = 0 (expando MUST be 0 per LLP 0002!) */
                    e_str64(b, R_ZR, 10, arrSize + 8u);
                    if (rc == CH_ELEM_PACKED_SV) {
                        uint64_t empty2 = ((uint64_t)CH_SV_EMPTY << 32) | (uint64_t)CH_SV_EMPTY;
                        e_imm64(b, 11, empty2);
                        for (uint32_t s = 0; s < cap; s += 2u) {
                            e_str64(b, 11, 10, arrSize + (uint32_t)sizeof(ChSmallValueArrayCell) + s * 4u);
                        }
                    }
                    e_mov32(b, 0, 0);
                    e_movk64(b, 0, 0xFFFEu, 3);
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_NEW_OBJ_BUF: {
                e_mov64(b, 0, R_VM);
                e_mov64(b, 1, R_FP);
                e_imm32(b, 2, bx);
                e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, newObjBuf));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                bb_obj_clear(&jc);
                break;
            }

            case CH_OP_NEW_ARR_BUF: {
                e_mov64(b, 0, R_VM);
                e_mov64(b, 1, R_FP);
                e_imm32(b, 2, bx);
                e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, newArrBuf));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                bb_obj_clear(&jc);
                break;
            }

            case CH_OP_GET_PROP: {
                pc++;
                uint32_t ext = canon[pc];
                uint32_t ic = ext >> 16;
                int useBb = bb_is_cached(&jc, rb);
                int popBb = (jc.hasBbObjCache && a != rb &&
                             jit_reg_reused_as_obj_in_bb(canon, codeLen, isTarget, pc + 1u, rb, bb_is_this(&jc, rb))) ? 1 : 0;
                jit_emit_get_prop_pic(&jc, b, a, rb, ext & 0xFFFFu, ic, useBb, popBb, fm, vm);
                uint32_t psv = 0;
                if (jc.regPeekValid[rb] && fm->ics != NULL && ic < fm->numIcs &&
                    jit_peek_prop_sv(vm, jc.regPeekSv[rb], &fm->ics[ic], &psv)) {
                    jc.regPeekValid[a] = 1u;
                    jc.regPeekSv[a] = psv;
                } else {
                    jc.regPeekValid[a] = 0u;
                }
                if (a == rb) {
                    bb_kill_reg(&jc, a);
                } else if (popBb) {
                    if (!useBb) bb_set_obj(&jc, rb);
                    bb_kill_reg(&jc, a);
                } else {
                    bb_kill_reg(&jc, a);
                }
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_SET_PROP: {
                pc++;
                uint32_t ext = canon[pc];
                uint32_t rawAtom = (ext & 0xFFFFu) | (rc != 0u ? 0x80000000u : 0u);
                int useBb = bb_is_cached(&jc, a);
                int popBb = (jc.hasBbObjCache &&
                             jit_reg_reused_as_obj_in_bb(canon, codeLen, isTarget, pc + 1u, a, bb_is_this(&jc, a))) ? 1 : 0;
                jit_emit_set_prop_pic(&jc, b, a, rb, rawAtom, ext >> 16, useBb, popBb, fm, vm);
                if (popBb) {
                    if (!useBb) bb_set_obj(&jc, a);
                } else if (!useBb) {
                    /* SET_PROP on a non-cached obj could alias & mutate shape of old bbObj */
                    bb_obj_clear(&jc);
                }
                break;
            }

            case CH_OP_GET_ELEM: {
                if (jc.virtArgsActive && va_has(&jc, rb)) {
                    /* Virtual read-only arguments[i]: read directly from fp->argPtr[i] with zero heap alloc! */
                    uint32_t matCold = jc.coldB.len;
                    e_load_reg(&jc.coldB, 9, rb);
                    e_cmp64(&jc.coldB, 9, R_UNDEF);
                    uint32_t brAlreadyM = e_bcond_raw(&jc.coldB, A64_NE, 0);
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_mov64(&jc.coldB, 1, R_FP);
                    e_imm32(&jc.coldB, 2, 0xFFFFu);
                    e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, loadArguments));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 9, R_SP, jc.scratch0Off);
                    patch_b19_local(&jc.coldB, brAlreadyM, jc.coldB.len);
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_mov64(&jc.coldB, 1, 9);
                    e_load_reg(&jc.coldB, 2, rc);
                    e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, getElem));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    uint32_t brMatBack = e_b_raw(&jc.coldB, 0);

                    e_load_reg(b, 0, rb);
                    e_cmp64(b, 0, R_UNDEF);
                    jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, matCold);
                    e_load_reg(b, 1, rc);
                    if (!kn_get(&jc, rc)) {
                        e_cmp64(b, 1, R_TAGBASE);
                        jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, matCold);
                    }
                    e_fmov_d_x(b, 1, 1);
                    e_fjcvtzs(b, 11, 1);
                    jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, matCold);
                    e_ldr16(b, 12, R_FP, (uint32_t)offsetof(ChCallFrame, argc));
                    e_cmp32(b, 11, 12);
                    jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_HS, 0), FIX_BC19, TGT_COLD, matCold);
                    e_ldr64(b, 10, R_FP, (uint32_t)offsetof(ChCallFrame, argPtr));
                    e_ldr64_idx(b, 0, 10, 11);
                    e_store_reg(b, 0, a);
                    jc_add_fixup(&jc, 1, brMatBack, FIX_B26, TGT_MAIN, b->len);
                    kn_clr(&jc, a);
                    break;
                }
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, rb);
                e_load_reg(&jc.coldB, 2, rc);
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, getElem));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rc);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                if (!kn_get(&jc, rc)) {
                    e_cmp64(b, 1, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 1, 1);
                e_fjcvtzs(b, 11, 1);
                uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br3, FIX_BC19, TGT_COLD, coldIdx);
                e_cmp32(b, 11, R_ZR);
                uint32_t br3Neg = e_bcond_raw(b, A64_LT, 0);
                jc_add_fixup(&jc, 0, br3Neg, FIX_BC19, TGT_COLD, coldIdx);

                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);

                e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(b, 12); /* CH_FLAG_ARRAY_HAS_PROPS */
                uint32_t brHasProps = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brHasProps, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp64(b, 11, 12);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brOob, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChArrayCell, storage));
                uint32_t brNoStor = e_cbz32_raw(b, 12, 0);
                jc_add_fixup(&jc, 0, brNoStor, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 12, R_CAGE, 12, 0);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brIsSv = e_cbnz32_raw(b, 9, 0);

                e_ldr32(b, 9, 12, (uint32_t)offsetof(ChDoubleArrayCell, len));
                e_cmp64(b, 11, 9);
                uint32_t brDblOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brDblOob, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_imm(b, 12, 12, (uint32_t)sizeof(ChDoubleArrayCell));
                e_ldr64_idx(b, 0, 12, 11);
                e_store_reg(b, 0, a);
                uint32_t brDoneDbl = e_b_raw(b, 0);

                patch_b19_local(b, brIsSv, b->len);
                e_ldr32(b, 9, 12, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                e_cmp64(b, 11, 9);
                uint32_t brSvOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brSvOob, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_imm(b, 12, 12, (uint32_t)sizeof(ChSmallValueArrayCell));
                e_ldr32_idx(b, 13, 12, 11);
                e_cmp32_imm(b, 13, CH_SV_EMPTY);
                uint32_t brHole = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brHole, FIX_BC19, TGT_COLD, coldIdx);
                e_mov32(b, 0, 13);
                e_unpack_sv_inline(&jc, b);
                e_store_reg(b, 0, a);
                uint32_t brDoneSv = e_b_raw(b, 0);

                patch_b19_local(b, brNotArr, b->len);
                e_cmp32_imm(b, 9, CH_CELL_TYPED_ARRAY);
                uint32_t brNotTa = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotTa, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp64(b, 11, 12);
                uint32_t brTaOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brTaOob, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 12, 10, (uint32_t)offsetof(ChTypedArrayCell, buffer));
                uint32_t brTaNoBuf = e_cbz32_raw(b, 12, 0);
                jc_add_fixup(&jc, 0, brTaNoBuf, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 12, R_CAGE, 12, 0);
                e_ldr8(b, 9, 12, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0xC0(b, 9);
                uint32_t brTaBadAb = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brTaBadAb, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(b, 12, 12, (uint32_t)offsetof(ChArrayBufferCell, data));
                e_ldr32(b, 13, 10, (uint32_t)offsetof(ChTypedArrayCell, byteOffset));
                e_add64_uxtw(b, 12, 12, 13, 0);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brNotU8 = e_cbnz32_raw(b, 9, 0);
                e_ldr8_idx(b, 9, 12, 11);
                e_ucvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                uint32_t brDoneU8 = e_b_raw(b, 0);
                patch_b19_local(b, brNotU8, b->len);
                e_cmp32_imm(b, 9, CH_TA_INT32);
                uint32_t brNotI32 = e_bcond_raw(b, A64_NE, 0);
                e_ldr32_idx(b, 9, 12, 11);
                e_scvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                uint32_t brDoneI32 = e_b_raw(b, 0);
                patch_b19_local(b, brNotI32, b->len);
                e_cmp32_imm(b, 9, CH_TA_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotF64, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64_idx(b, 0, 12, 11);
                e_fmov_d_x(b, 0, 0);
                e_fcmp(b, 0, 0);
                uint32_t brF64Ok = e_bcond_raw(b, A64_VC, 0);
                e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                patch_b19_local(b, brF64Ok, b->len);
                e_store_reg(b, 0, a);

                uint32_t geDone = b->len;
                patch_b26_local(b, brDoneDbl, geDone);
                patch_b26_local(b, brDoneSv, geDone);
                patch_b26_local(b, brDoneU8, geDone);
                patch_b26_local(b, brDoneI32, geDone);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, geDone);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_SET_ELEM: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_load_reg(&jc.coldB, 2, a);
                e_load_reg(&jc.coldB, 3, rb);
                e_load_reg(&jc.coldB, 4, rc);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, setElem));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, a);
                e_load_reg(b, 2, rb);
                e_load_reg(b, 1, rc);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                if (!kn_get(&jc, rb)) {
                    e_cmp64(b, 2, R_TAGBASE);
                    uint32_t br2 = e_bcond_raw(b, A64_HS, 0);
                    jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_fmov_d_x(b, 1, 2);
                e_fcvtzu_x_d(b, 13, 1);
                e_ucvtf_d_x(b, 2, 13);
                e_fcmp(b, 1, 2);
                uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br3, FIX_BC19, TGT_COLD, coldIdx);

                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);

                e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x30(b, 12);
                uint32_t brFl1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brFl1, FIX_BC19, TGT_COLD, coldIdx);
                e_tst32_0x80(b, 12);
                uint32_t brFl2 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brFl2, FIX_BC19, TGT_COLD, coldIdx);

                /* Cold inline append for arr[arr.length] = val (when len < cap & pristine Array/Object.prototype!) */
                uint32_t appendCold = jc.coldB.len;
                uint32_t brAppendBack = 0;
                {
                    JitBuf *cb = &jc.coldB;
                    e_ldr32(cb, 9, 10, (uint32_t)offsetof(ChArrayCell, proto));
                    e_ldr32(cb, 11, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                    e_cmp32(cb, 9, 11);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_cbz32_raw(cb, 9, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr32(cb, 12, R_VM, (uint32_t)offsetof(ChVmState, objectProto));
                    e_cbz32_raw(cb, 12, (int32_t)coldIdx - (int32_t)cb->len);
                    e_add64_uxtw(cb, 9, R_CAGE, 9, 0); /* arrayProtoPtr */
                    e_ldr32(cb, 15, 9, (uint32_t)offsetof(ChCellHeader, extra));
                    e_ldr32(cb, 11, R_VM, (uint32_t)offsetof(ChVmState, safeArrayProtoShape));
                    e_cmp32(cb, 15, 11);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr32(cb, 15, 9, (uint32_t)offsetof(ChObjectCell, proto));
                    e_cmp32(cb, 15, 12);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_add64_uxtw(cb, 9, R_CAGE, 12, 0); /* objectProtoPtr */
                    e_ldr32(cb, 15, 9, (uint32_t)offsetof(ChCellHeader, extra));
                    e_ldr32(cb, 11, R_VM, (uint32_t)offsetof(ChVmState, safeObjectProtoShape));
                    e_cmp32(cb, 15, 11);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr32(cb, 15, 9, (uint32_t)offsetof(ChObjectCell, proto));
                    e_cbnz32_raw(cb, 15, (int32_t)coldIdx - (int32_t)cb->len);

                    e_ldr32(cb, 14, 10, (uint32_t)offsetof(ChArrayCell, storage));
                    e_cbz32_raw(cb, 14, (int32_t)coldIdx - (int32_t)cb->len);
                    e_add64_uxtw(cb, 14, R_CAGE, 14, 0); /* storPtr */
                    e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChCellHeader, extra)); /* cap */
                    e_cmp32(cb, 13, 9);
                    e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr32(cb, 9, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(cb, 9, 13);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr16(cb, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                    uint32_t brAppSv = e_cbnz32_raw(cb, 9, 0);

                    /* PACKED_DOUBLE append */
                    e_cmp64(cb, 1, R_TAGBASE);
                    e_bcond_raw(cb, A64_HS, (int32_t)coldIdx - (int32_t)cb->len);
                    e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_str64_idx(cb, 1, 15, 13);
                    uint32_t brAppBump = e_b_raw(cb, 0);

                    /* PACKED_SV append (SMI or OBJECT without needing WB) */
                    patch_b19_local(cb, brAppSv, cb->len);
                    e_cmp64(cb, 1, R_TAGBASE);
                    uint32_t brAppNotNum = e_bcond_raw(cb, A64_HS, 0);
                    e_fmov_d_x(cb, 0, 1);
                    e_fjcvtzs(cb, 2, 0);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_lsl32(cb, 9, 2, 3);
                    e_asr32(cb, 9, 9, 3);
                    e_cmp32(cb, 9, 2);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_lsl32(cb, 2, 2, 3);
                    e_orr32_3(cb, 2, 2);
                    uint32_t brAppStoreSv = e_b_raw(cb, 0);

                    patch_b19_local(cb, brAppNotNum, cb->len);
                    e_lsr64(cb, 9, 1, 48);
                    e_cmp32_val(cb, 9, 0xFFFEu, 11);
                    e_bcond_raw(cb, A64_NE, (int32_t)coldIdx - (int32_t)cb->len);
                    e_mov32(cb, 2, 1);
                    e_cbz32_raw(cb, 2, (int32_t)coldIdx - (int32_t)cb->len);
                    e_ldr8(cb, 12, 14, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x08(cb, 12); /* CH_FLAG_OLD_GEN */
                    uint32_t brAppNurs = e_bcond_raw(cb, A64_EQ, 0);
                    e_tst32_0x04(cb, 12); /* CH_FLAG_REMEMBERED */
                    uint32_t brAppRem = e_bcond_raw(cb, A64_NE, 0);
                    e_ldr32(cb, 9, R_VM, (uint32_t)offsetof(ChVmState, barrierLimit));
                    e_cmp32(cb, 2, 9);
                    e_bcond_raw(cb, A64_LO, (int32_t)coldIdx - (int32_t)cb->len);
                    patch_b19_local(cb, brAppNurs, cb->len);
                    patch_b19_local(cb, brAppRem, cb->len);

                    patch_b26_local(cb, brAppStoreSv, cb->len);
                    e_add64_imm(cb, 15, 14, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str32_idx(cb, 2, 15, 13);

                    patch_b26_local(cb, brAppBump, cb->len);
                    e_add32_imm(cb, 13, 13, 1);
                    e_str32(cb, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_str32(cb, 13, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    brAppendBack = e_b_raw(cb, 0);
                }

                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp64(b, 13, 14);
                uint32_t brAppend = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brAppend, FIX_BC19, TGT_COLD, appendCold);
                uint32_t brOob = e_bcond_raw(b, A64_HI, 0);
                jc_add_fixup(&jc, 0, brOob, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChArrayCell, storage));
                uint32_t brNoStor = e_cbz32_raw(b, 14, 0);
                jc_add_fixup(&jc, 0, brNoStor, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 14, R_CAGE, 14, 0);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brIsSv = e_cbnz32_raw(b, 9, 0);

                e_cmp64(b, 1, R_TAGBASE);
                uint32_t brValNonNum = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brValNonNum, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 9, 14, (uint32_t)offsetof(ChDoubleArrayCell, len));
                e_cmp64(b, 13, 9);
                uint32_t brDblOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brDblOob, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_imm(b, 14, 14, (uint32_t)sizeof(ChDoubleArrayCell));
                e_str64_idx(b, 1, 14, 13);
                uint32_t brDoneDbl = e_b_raw(b, 0);

                patch_b19_local(b, brIsSv, b->len);
                e_ldr32(b, 9, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                e_cmp64(b, 13, 9);
                uint32_t brSvOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brSvOob, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr8(b, 12, 14, (uint32_t)offsetof(ChCellHeader, flags));
                e_add64_imm(b, 15, 14, (uint32_t)sizeof(ChSmallValueArrayCell));
                e_ldr32_idx(b, 9, 15, 13);
                e_cmp32_imm(b, 9, CH_SV_EMPTY);
                uint32_t brSvHole = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brSvHole, FIX_BC19, TGT_COLD, coldIdx);
                e_pack_sv_inline(&jc, b, coldIdx, 1, 0, 12);
                e_emit_wb_guard(&jc, b, 14, 12, coldIdx);
                e_str32_idx(b, 2, 15, 13);
                uint32_t brDoneSv = e_b_raw(b, 0);

                patch_b19_local(b, brNotArr, b->len);
                e_cmp32_imm(b, 9, CH_CELL_TYPED_ARRAY);
                uint32_t brNotTa = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotTa, FIX_BC19, TGT_COLD, coldIdx);
                e_cmp64(b, 1, R_TAGBASE);
                uint32_t brTaVal = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brTaVal, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp64(b, 13, 14);
                uint32_t brTaOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brTaOob, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChTypedArrayCell, buffer));
                uint32_t brTaNoBuf = e_cbz32_raw(b, 14, 0);
                jc_add_fixup(&jc, 0, brTaNoBuf, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 14, R_CAGE, 14, 0);
                e_ldr8(b, 9, 14, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0xC0(b, 9);
                uint32_t brTaBadAb = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brTaBadAb, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(b, 9, 14, (uint32_t)offsetof(ChCellHeader, aux));
                e_tst32_0x02(b, 9);
                uint32_t brTaImm = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brTaImm, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(b, 14, 14, (uint32_t)offsetof(ChArrayBufferCell, data));
                e_ldr32(b, 15, 10, (uint32_t)offsetof(ChTypedArrayCell, byteOffset));
                e_add64_uxtw(b, 14, 14, 15, 0);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brNotU8 = e_cbnz32_raw(b, 9, 0);
                e_fmov_d_x(b, 0, 1);
                e_fjcvtzs(b, 9, 0);
                e_str8_idx(b, 9, 14, 13);
                uint32_t brDoneU8 = e_b_raw(b, 0);
                patch_b19_local(b, brNotU8, b->len);
                e_cmp32_imm(b, 9, CH_TA_INT32);
                uint32_t brNotI32 = e_bcond_raw(b, A64_NE, 0);
                e_fmov_d_x(b, 0, 1);
                e_fjcvtzs(b, 9, 0);
                e_str32_idx(b, 9, 14, 13);
                uint32_t brDoneI32 = e_b_raw(b, 0);
                patch_b19_local(b, brNotI32, b->len);
                e_cmp32_imm(b, 9, CH_TA_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotF64, FIX_BC19, TGT_COLD, coldIdx);
                e_str64_idx(b, 1, 14, 13);

                uint32_t seDone = b->len;
                patch_b26_local(b, brDoneDbl, seDone);
                patch_b26_local(b, brDoneSv, seDone);
                patch_b26_local(b, brDoneU8, seDone);
                patch_b26_local(b, brDoneI32, seDone);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, seDone);
                jc_add_fixup(&jc, 1, brAppendBack, FIX_B26, TGT_MAIN, seDone);
                break;
            }

            case CH_OP_GET_LENGTH: {
                if (jc.virtArgsActive && va_has(&jc, rb)) {
                    /* Virtual read-only arguments.length -> fp->argc in 4 instructions! */
                    uint32_t coldIdx = jc.coldB.len;
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_load_reg(&jc.coldB, 1, rb);
                    e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, getLength));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    uint32_t brBack = e_b_raw(&jc.coldB, 0);

                    e_load_reg(b, 0, rb);
                    e_cmp64(b, 0, R_UNDEF);
                    jc_add_fixup(&jc, 0, e_bcond_raw(b, A64_NE, 0), FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr16(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, argc));
                    e_ucvtf_d_w(b, 0, 9);
                    e_fmov_x_d(b, 0, 0);
                    e_store_reg(b, 0, a);
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                    kn_clr(&jc, a);
                    break;
                }
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, rb);
                e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, getLength));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, rb);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t brNotArr = e_bcond_raw(b, A64_NE, 0);
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_ucvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                uint32_t brDoneArr = e_b_raw(b, 0);

                /* TypedArray fast path! */
                patch_b19_local(b, brNotArr, b->len);
                e_cmp32_imm(b, 9, CH_CELL_TYPED_ARRAY);
                uint32_t brNotTa = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotTa, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x40(b, 9); /* CH_FLAG_TA_HAS_PROPS */
                uint32_t brTaHasProps = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brTaHasProps, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 11, 10, (uint32_t)offsetof(ChTypedArrayCell, buffer));
                uint32_t brNoBuf = e_cbz32_raw(b, 11, 0);
                jc_add_fixup(&jc, 0, brNoBuf, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0xC0(b, 9); /* detached | resizable */
                uint32_t brTaBad = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brTaBad, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_ucvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);
                uint32_t brDoneTa = e_b_raw(b, 0);

                /* ASCII string fast path */
                patch_b19_local(b, brNotObj, b->len);
                e_cmp32_val(b, 9, 0xFFFCu, 10);
                uint32_t brNotStr = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNotStr, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(b, 9);
                uint32_t brNotAscii = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brNotAscii, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_ucvtf_d_w(b, 0, 9);
                e_fmov_x_d(b, 0, 0);
                e_store_reg(b, 0, a);

                patch_b26_local(b, brDoneArr, b->len);
                patch_b26_local(b, brDoneTa, b->len);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_ARRAY_PUSH: {
                /* Inline push when arr is CH_CELL_ARRAY, flags clean, len < cap, nursery/SMI */
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, a);
                e_load_reg(&jc.coldB, 2, rb);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, arrayPush));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, a);
                e_load_reg(b, 1, rb);
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 10);
                uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
                e_cmp32_imm(b, 9, CH_CELL_ARRAY);
                uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x30(b, 9);
                uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br3, FIX_BC19, TGT_COLD, coldIdx);
                e_tst32_0x80(b, 9);
                uint32_t br4 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br4, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChArrayCell, storage));
                uint32_t br5 = e_cbz32_raw(b, 14, 0);
                jc_add_fixup(&jc, 0, br5, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 14, R_CAGE, 14, 0); /* storPtr */
                e_ldr32(b, 9, 14, (uint32_t)offsetof(ChCellHeader, extra)); /* cap */
                e_cmp32(b, 13, 9);
                uint32_t brFull = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brFull, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux));
                uint32_t brIsSv = e_cbnz32_raw(b, 9, 0);

                /* PACKED_DOUBLE push */
                e_cmp64(b, 1, R_TAGBASE);
                uint32_t brNonNum = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brNonNum, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_imm(b, 15, 14, (uint32_t)sizeof(ChDoubleArrayCell));
                e_str64_idx(b, 1, 15, 13);
                e_add32_imm(b, 13, 13, 1);
                e_str32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_str32(b, 13, 14, (uint32_t)offsetof(ChDoubleArrayCell, len));
                uint32_t brDoneD = e_b_raw(b, 0);

                /* PACKED_SV push */
                patch_b19_local(b, brIsSv, b->len);
                e_ldr8(b, 12, 14, (uint32_t)offsetof(ChCellHeader, flags));
                e_pack_sv_inline(&jc, b, coldIdx, 1, 0, 12);
                e_emit_wb_guard(&jc, b, 14, 12, coldIdx);
                e_add64_imm(b, 15, 14, (uint32_t)sizeof(ChSmallValueArrayCell));
                e_str32_idx(b, 2, 15, 13);
                e_add32_imm(b, 13, 13, 1);
                e_str32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_str32(b, 13, 14, (uint32_t)offsetof(ChSmallValueArrayCell, len));

                patch_b26_local(b, brDoneD, b->len);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }

            case CH_OP_NEW_CLOSURE: {
                uint32_t gfn = fm->closureBase + bx;
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, bx);
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, newClosure));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                /* Inline nursery closure bump alloc if target is already materialized & plainFnProto */
                if ((gfn & CH_UNMAT_FN_BIT) == 0u && gfn < vm->numFuncs &&
                    (vm->funcs[gfn].pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) != 0u &&
                    vm->funcs[gfn].numUpvalues <= 32u) {
                    uint32_t upv = vm->funcs[gfn].numUpvalues;
                    uint8_t clFlags = vm->funcs[gfn].closureFlags;
                    uint32_t clSize = (uint32_t)((sizeof(ChClosureCell) + (size_t)upv * 4u + 7u) & ~(size_t)7u);
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    uint32_t brStress = e_cbnz32_raw(b, 9, 0);
                    jc_add_fixup(&jc, 0, brStress, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 0, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add32_imm(b, 9, 0, clSize);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9, 10);
                    uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
                    jc_add_fixup(&jc, 0, brOom, FIX_BC19, TGT_COLD, coldIdx);
                    e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                    uint64_t hdrWord = (uint64_t)CH_CELL_CLOSURE | ((uint64_t)clFlags << 8) | ((uint64_t)upv << 16) | ((uint64_t)gfn << 32);
                    e_imm64(b, 11, hdrWord);
                    e_str64(b, 11, 10, 0);
                    e_str64(b, R_ZR, 10, 8); /* env = 0, pad = 0 */
                    if (upv > 0u) {
                        uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                        e_imm64(b, 11, undef2);
                        for (uint32_t u = 0; u < upv; u += 2u) {
                            e_str64(b, 11, 10, (uint32_t)sizeof(ChClosureCell) + u * 4u);
                        }
                    }
                    e_mov32(b, 0, 0);
                    e_movk64(b, 0, 0xFFFDu, 3);
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_SET_CL_UPVAL: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, a);
                e_imm32(&jc.coldB, 2, rb);
                e_load_reg(&jc.coldB, 3, rc);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, setClUpval));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, a);
                e_load_reg(b, 1, rc);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_pack_sv_inline(&jc, b, coldIdx, 1, 0, 12);
                e_emit_wb_guard(&jc, b, 10, 12, coldIdx);
                e_str32(b, 2, 10, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }

            case CH_OP_GET_UPVAL:
                e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr32(b, 0, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                e_unpack_sv_inline(&jc, b);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                break;

            case CH_OP_NEW_CELL: {
                /* Inline 16-byte nursery ChUpvalCell allocation (EarleyBoyer #1 hotspot!) */
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, rb);
                e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, newCell));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                uint32_t brStress = e_cbnz32_raw(b, 9, 0);
                jc_add_fixup(&jc, 0, brStress, FIX_BC19, TGT_COLD, coldIdx);
                e_load_reg(b, 1, rb);
                e_pack_sv_inline(&jc, b, coldIdx, 1, 0, 0xFFu);
                e_ldr32(b, 0, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add32_imm(b, 9, 0, (uint32_t)sizeof(ChUpvalCell));
                e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                e_cmp32(b, 9, 10);
                uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
                jc_add_fixup(&jc, 0, brOom, FIX_BC19, TGT_COLD, coldIdx);
                e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                e_movz64(b, 11, CH_CELL_UPVAL_CELL, 0);
                e_str64(b, 11, 10, 0);
                e_str32(b, 2, 10, (uint32_t)offsetof(ChUpvalCell, slot));
                e_str32(b, R_ZR, 10, (uint32_t)offsetof(ChUpvalCell, pad));
                e_mov32(b, 0, 0);
                e_movk64(b, 0, 0xFFFFu, 3); /* CH_PTAG_CELL */
                e_store_reg(b, 0, a);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_LOAD_CELL: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, tdzThrow));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 9, rb);
                e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                e_ldr32(b, 0, 9, (uint32_t)offsetof(ChUpvalCell, slot));
                e_cmp32_imm(b, 0, CH_SV_EMPTY);
                uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brTdz, FIX_BC19, TGT_COLD, coldIdx);
                e_unpack_sv_inline(&jc, b);
                e_store_reg(b, 0, a);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_STORE_CELL: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, a);
                e_load_reg(&jc.coldB, 2, rb);
                e_imm32(&jc.coldB, 3, rc != 0u ? 1u : 0u);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, storeCell));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, a);
                e_load_reg(b, 1, rb);
                e_add64_uxtw(b, 10, R_CAGE, 0, 0);
                if (rc != 0u) {
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChUpvalCell, slot));
                    e_cmp32_imm(b, 9, CH_SV_EMPTY);
                    uint32_t brTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(&jc, 0, brTdz, FIX_BC19, TGT_COLD, coldIdx);
                }
                e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_pack_sv_inline(&jc, b, coldIdx, 1, 0, 12);
                e_emit_wb_guard(&jc, b, 10, 12, coldIdx);
                e_str32(b, 2, 10, (uint32_t)offsetof(ChUpvalCell, slot));
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }

            case CH_OP_GET_GLOBAL: {
                pc++;
                uint32_t ext = canon[pc];
                uint32_t atomId = ext & 0xFFFFu;
                uint32_t icIdx = ext >> 16;

                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_imm32(&jc.coldB, 1, atomId);
                e_imm64(&jc.coldB, 2, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, getGlobal));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                /* Hybrid baked fast path for warmed immutable globalObj / globalLexEnv shapes
                 * (0 IC memory loads, 0 picEpoch loads!), falling through to dynamic IC on shape change! */
                if (fm->ics != NULL && icIdx < fm->numIcs) {
                    uint32_t brBakedHit = 0;
                    int hasBakedGlobal = 0;
                    {
                        const ChPicEntry ge = fm->ics[icIdx].entries[0];
                        uint32_t gek = ge.kindEpoch & 0xFFu;
                        if (ge.shapeId != 0u && (ge.kindEpoch >> 8) == vm->picEpoch &&
                            (gek == CH_PIC_OWN_OVERFLOW || gek == CH_PIC_OWN_INLINE ||
                             gek == CH_PIC_GLOBAL_LEX_INLINE || gek == CH_PIC_GLOBAL_LEX_OVERFLOW)) {
                            uint32_t failB[4]; uint32_t failC = 0;
                            uint32_t vmOff = (gek == CH_PIC_OWN_OVERFLOW || gek == CH_PIC_OWN_INLINE)
                                ? (uint32_t)offsetof(ChVmState, globalObj)
                                : (uint32_t)offsetof(ChVmState, globalLexEnv);
                            e_ldr32(b, 10, R_VM, vmOff);
                            failB[failC++] = e_cbz32_raw(b, 10, 0);
                            e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                            e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                            e_cmp32_val(b, 9, ge.shapeId, 11);
                            failB[failC++] = e_bcond_raw(b, A64_NE, 0);
                            if (gek == CH_PIC_OWN_OVERFLOW || gek == CH_PIC_GLOBAL_LEX_OVERFLOW) {
                                e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                                failB[failC++] = e_cbz32_raw(b, 10, 0);
                                e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                                e_ldr32(b, 0, 10, (uint32_t)sizeof(ChSmallValueArrayCell) + ge.slot * 4u);
                            } else {
                                e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + ge.slot * 4u);
                            }
                            if (gek == CH_PIC_GLOBAL_LEX_INLINE || gek == CH_PIC_GLOBAL_LEX_OVERFLOW) {
                                e_cmp32_imm(b, 0, CH_SV_EMPTY);
                                failB[failC++] = e_bcond_raw(b, A64_EQ, 0);
                            }
                            brBakedHit = e_b_raw(b, 0);
                            hasBakedGlobal = 1;
                            for (uint32_t f = 0; f < failC; f++) patch_b19_local(b, failB[f], b->len);
                        }
                    }

                    e_imm64(b, 11, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
                    e_ldr32(b, 13, 11, (uint32_t)offsetof(ChPicEntry, kindEpoch));
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
                    e_lsr32(b, 12, 13, 8);
                    e_cmp32(b, 12, 9);
                    uint32_t brEp = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brEp, FIX_BC19, TGT_COLD, coldIdx);
                    e_and32_ff(b, 13, 13);
                    e_ldr32(b, 14, 11, (uint32_t)offsetof(ChPicEntry, shapeId));
                    e_ldr32(b, 15, 11, (uint32_t)offsetof(ChPicEntry, slot));

                    /* CH_PIC_OWN_OVERFLOW (2) - most common for user globals! */
                    e_cmp32_imm(b, 13, CH_PIC_OWN_OVERFLOW);
                    uint32_t brNotGO = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalObj));
                    uint32_t brGOZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGOZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 14);
                    uint32_t brGOSh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brGOSh, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                    uint32_t brGONo = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGONo, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 0, 10, 15);
                    uint32_t brHitGO = e_b_raw(b, 0);

                    /* CH_PIC_OWN_INLINE (1) */
                    patch_b19_local(b, brNotGO, b->len);
                    e_cmp32_imm(b, 13, CH_PIC_OWN_INLINE);
                    uint32_t brNotGI = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalObj));
                    uint32_t brGIZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGIZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 14);
                    uint32_t brGISh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brGISh, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChObjectCell));
                    e_ldr32_idx(b, 0, 10, 15);
                    uint32_t brHitGI = e_b_raw(b, 0);

                    /* CH_PIC_GLOBAL_LEX_INLINE (7) */
                    patch_b19_local(b, brNotGI, b->len);
                    e_cmp32_imm(b, 13, CH_PIC_GLOBAL_LEX_INLINE);
                    uint32_t brNotLI = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalLexEnv));
                    uint32_t brLIZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brLIZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 14);
                    uint32_t brLISh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brLISh, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChObjectCell));
                    e_ldr32_idx(b, 0, 10, 15);
                    e_cmp32_imm(b, 0, CH_SV_EMPTY);
                    uint32_t brLITdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(&jc, 0, brLITdz, FIX_BC19, TGT_COLD, coldIdx);
                    uint32_t brHitLI = e_b_raw(b, 0);

                    /* CH_PIC_GLOBAL_LEX_OVERFLOW (8) */
                    patch_b19_local(b, brNotLI, b->len);
                    e_cmp32_imm(b, 13, CH_PIC_GLOBAL_LEX_OVERFLOW);
                    uint32_t brNotLO = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brNotLO, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalLexEnv));
                    uint32_t brLOZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brLOZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 14);
                    uint32_t brLOSh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brLOSh, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                    uint32_t brLONo = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brLONo, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 0, 10, 15);
                    e_cmp32_imm(b, 0, CH_SV_EMPTY);
                    uint32_t brLOTdz = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(&jc, 0, brLOTdz, FIX_BC19, TGT_COLD, coldIdx);

                    uint32_t unpBlk = b->len;
                    if (hasBakedGlobal) patch_b26_local(b, brBakedHit, unpBlk);
                    patch_b26_local(b, brHitGO, unpBlk);
                    patch_b26_local(b, brHitGI, unpBlk);
                    patch_b26_local(b, brHitLI, unpBlk);
                    e_unpack_sv_inline(&jc, b);
                    e_store_reg(b, 0, a);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                jc.regGlobalIc[a] = (int32_t)icIdx;
                {
                    uint32_t gsv = 0;
                    if (fm->ics != NULL && icIdx < fm->numIcs && jit_peek_global_sv(vm, &fm->ics[icIdx], &gsv)) {
                        jc.regPeekValid[a] = 1u;
                        jc.regPeekSv[a] = gsv;
                    } else {
                        jc.regPeekValid[a] = 0u;
                    }
                }
                break;
            }

            case CH_OP_SET_GLOBAL: {
                pc++;
                uint32_t ext = canon[pc];
                uint32_t atomId = ext & 0xFFFFu;
                uint32_t icIdx = ext >> 16;

                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_imm32(&jc.coldB, 1, atomId);
                e_load_reg(&jc.coldB, 2, a);
                e_imm64(&jc.coldB, 3, (uint64_t)(uintptr_t)(fm->ics ? &fm->ics[icIdx] : NULL));
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, setGlobal));
                e_check_status_cold(&jc, &jc.coldB, 1);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                if (fm->ics != NULL && icIdx < fm->numIcs) {
                    e_load_reg(b, 1, a);
                    e_imm64(b, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
                    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
                    e_lsr32(b, 12, 13, 8);
                    e_cmp32(b, 12, 9);
                    uint32_t brEp = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brEp, FIX_BC19, TGT_COLD, coldIdx);
                    e_and32_ff(b, 13, 13);
                    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
                    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, shapeId));

                    /* CH_PIC_OWN_OVERFLOW (2) on globalObj */
                    e_cmp32_imm(b, 13, CH_PIC_OWN_OVERFLOW);
                    uint32_t brNotGO = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalObj));
                    uint32_t brGOZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGOZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 16);
                    uint32_t brGOSh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brGOSh, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 10, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                    uint32_t brGONo = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGONo, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                    e_pack_sv_inline(&jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
                    e_emit_wb_guard(&jc, b, 10, 12, coldIdx);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str32_idx(b, 2, 10, 15);
                    uint32_t brDoneGO = e_b_raw(b, 0);

                    /* CH_PIC_OWN_INLINE (1) on globalObj */
                    patch_b19_local(b, brNotGO, b->len);
                    e_cmp32_imm(b, 13, CH_PIC_OWN_INLINE);
                    uint32_t brNotGI = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brNotGI, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, globalObj));
                    uint32_t brGIZ = e_cbz32_raw(b, 10, 0);
                    jc_add_fixup(&jc, 0, brGIZ, FIX_BC19, TGT_COLD, coldIdx);
                    e_add64_uxtw(b, 10, R_CAGE, 10, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9, 16);
                    uint32_t brGISh = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brGISh, FIX_BC19, TGT_COLD, coldIdx);
                    e_ldr8(b, 12, 10, (uint32_t)offsetof(ChCellHeader, flags));
                    e_pack_sv_inline(&jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
                    e_emit_wb_guard(&jc, b, 10, 12, coldIdx);
                    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChObjectCell));
                    e_str32_idx(b, 2, 10, 15);

                    patch_b26_local(b, brDoneGO, b->len);
                } else {
                    uint32_t brCold = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_B26, TGT_COLD, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }

            case CH_OP_CALL: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, jc.numRegs);
                e_load_reg(&jc.coldB, 3, rb);
                e_mov64(&jc.coldB, 4, R_UNDEF);
                uint32_t argByteOff = (rb + 1u) * 8u;
                if (argByteOff <= 0xFFFu) e_add64_imm(&jc.coldB, 5, R_REGS, argByteOff);
                else { e_imm32(&jc.coldB, 5, argByteOff); e_add64_reg(&jc.coldB, 5, R_REGS, 5); }
                e_imm32(&jc.coldB, 6, rc);
                e_add64_imm(&jc.coldB, 7, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, call));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                /* Speculative global-function leaf inlining, self-recursion BL, & baked direct JIT call! */
                uint32_t callDoneBrs[32];
                uint32_t callDoneCnt = 0;
                int specMode = 0; /* 1=self-rec BL, 2=inlined leaf, 3=baked direct JIT */
                uint32_t specFnId = 0;
                uint32_t gsv = 0;
                int hasGsv = 0;
                if (jc.regGlobalIc[rb] >= 0 && fm->ics != NULL && (uint32_t)jc.regGlobalIc[rb] < fm->numIcs) {
                    hasGsv = jit_peek_global_sv(vm, &fm->ics[(uint32_t)jc.regGlobalIc[rb]], &gsv);
                } else if (jc.regPeekValid[rb]) {
                    gsv = jc.regPeekSv[rb]; hasGsv = 1;
                }
                if (hasGsv && (gsv & CH_STAG_MASK) == CH_STAG_CLOSURE && (gsv & ~7u) != 0u) {
                    ChClosureCell gcl;
                    memcpy(&gcl, vm->cageBase + (gsv & ~7u), sizeof(gcl));
                    if (gcl.header.kind == CH_CELL_CLOSURE && gcl.header.extra < vm->numFuncs) {
                        uint32_t gfn = gcl.header.extra;
                        if (gfn == fnId && (fm->closureFlags & CH_FLAG_CLASS_CTOR) == 0u &&
                            rc <= fm->numRegs && fm->numRegs <= 255u) {
                            specMode = 1; specFnId = fnId;
                        } else if (gfn != fnId) {
                            uint32_t cCanonTmp[JIT_INL_MAX_WORDS];
                            uint8_t cMut = 0, cNest = 0;
                            if (jc.hasInlineLeaf &&
                                jit_can_inline_leaf(vm, fm, fnId, fnId, gfn, 0, 0u, 0, 0u, cCanonTmp, &cMut, &cNest) &&
                                (!cNest || jc.hasNestedInlineLeaf)) {
                                specMode = 2; specFnId = gfn;
                            } else {
                                const ChFuncMeta *gfm = &vm->funcs[gfn];
                                if (gfm->aotFn == NULL && jst->compileDepth <= 1u &&
                                    (gfm->pad0 & CH_FUNC_FLAG_COLD) == 0u &&
                                    gfm->code != NULL && gfm->codeLen > 0u && gfm->codeLen <= 256u &&
                                    gfm->code != chamois_interp_prep_stub_ptr() &&
                                    gfm->code != chamois_interp_empty_code_ptr() &&
                                    (gfm->pad1 & CH_FUNC_PAD1_REALM_MASK) == (fm->pad1 & CH_FUNC_PAD1_REALM_MASK)) {
                                    (void)chamois_jit_compile_fn(vm, gfn);
                                }
                                gfm = &vm->funcs[gfn];
                                if ((gfm->pad0 & CH_FUNC_FLAG_JIT) != 0u && gfm->aotFn != NULL &&
                                    gfm->pad1 == (uint16_t)vm->padFast &&
                                    (gfm->closureFlags & CH_FLAG_CLASS_CTOR) == 0u &&
                                    rc <= gfm->numRegs && gfm->numRegs <= 255u) {
                                    specMode = 3; specFnId = gfn;
                                }
                            }
                        }
                    }
                }

                e_load_reg(b, 0, rb);
                if (specMode != 0) {
                    uint32_t missBrs[6]; uint32_t missCnt = 0;
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFDu, 10);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    e_mov32(b, 15, 0);
                    missBrs[missCnt++] = e_cbz32_raw(b, 15, 0);
                    e_add64_uxtw(b, 10, R_CAGE, 15, 0);
                    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9, specFnId, 11);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    if (specMode == 2) {
                        e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                        missBrs[missCnt++] = e_cbnz32_raw(b, 9, 0);
                        uint32_t bailTramp = jc.coldB.len;
                        uint32_t brBailTr = e_b_raw(&jc.coldB, 0);
                        e_mov64(b, 1, R_UNDEF);
                        e_mov64(b, 14, R_ZR);
                        jit_emit_inlined_leaf(&jc, b, vm, &vm->funcs[specFnId], specFnId,
                                              a, rb, rc, 0u, 1, bailTramp,
                                              jc.inlineBaseOff, 0, 0u, 0, 0u, 0u, 0, 0u, 0,
                                              callDoneBrs, &callDoneCnt);
                        uint32_t dynReloadCold = jc.coldB.len;
                        patch_b26_local(&jc.coldB, brBailTr, dynReloadCold);
                        e_load_reg(&jc.coldB, 0, rb);
                        uint32_t dynCallCold = jc.coldB.len;
                        for (uint32_t mi = 0; mi < missCnt; mi++) {
                            jc_add_fixup(&jc, 0, missBrs[mi], FIX_BC19, TGT_COLD, dynCallCold);
                        }
                        e_mov64(&jc.coldB, 1, R_UNDEF);
                        e_emit_direct_call(&jc, &jc.coldB, a, rb + 1u, rc, coldIdx);
                        uint32_t brDynDone = e_b_raw(&jc.coldB, 0);
                        for (uint32_t di = 0; di < callDoneCnt; di++) patch_b26_local(b, callDoneBrs[di], b->len);
                        jc_add_fixup(&jc, 1, brDynDone, FIX_B26, TGT_MAIN, b->len);
                    } else {
                        e_mov64(b, 1, R_UNDEF);
                        jit_emit_baked_direct_call(&jc, b, &vm->funcs[specFnId], specFnId,
                                                   a, rb + 1u, rc, coldIdx, (specMode == 1) ? 1 : 0);
                        uint32_t dynCallCold = jc.coldB.len;
                        for (uint32_t mi = 0; mi < missCnt; mi++) {
                            jc_add_fixup(&jc, 0, missBrs[mi], FIX_BC19, TGT_COLD, dynCallCold);
                        }
                        e_mov64(&jc.coldB, 1, R_UNDEF);
                        e_emit_direct_call(&jc, &jc.coldB, a, rb + 1u, rc, coldIdx);
                        uint32_t brDynDone = e_b_raw(&jc.coldB, 0);
                        jc_add_fixup(&jc, 1, brDynDone, FIX_B26, TGT_MAIN, b->len);
                    }
                } else {
                    e_mov64(b, 1, R_UNDEF);
                    e_emit_direct_call(&jc, b, a, rb + 1u, rc, coldIdx);
                }
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                reg_global_clear_all(&jc);
                jc.regPeekValid[a] = 0u;
                bb_obj_clear(&jc);
                break;
            }

            case CH_OP_CALL_THIS:
            case CH_OP_TAIL_CALL: {
                int dstIsDead = (op == CH_OP_CALL_THIS) ? jit_reg_is_dead_at(canon, codeLen, hasTry, pc + 1u, a) : 0;
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, jc.numRegs);
                e_load_reg(&jc.coldB, 3, rb);
                e_load_reg(&jc.coldB, 4, rb + 1u);
                uint32_t argByteOff = (rb + 2u) * 8u;
                if (argByteOff <= 0xFFFu) e_add64_imm(&jc.coldB, 5, R_REGS, argByteOff);
                else { e_imm32(&jc.coldB, 5, argByteOff); e_add64_reg(&jc.coldB, 5, R_REGS, 5); }
                e_imm32(&jc.coldB, 6, rc | (dstIsDead ? 0x80000000u : 0u));
                e_add64_imm(&jc.coldB, 7, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, call));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rb + 1u);
                e_emit_direct_call(&jc, b, a, rb + 2u, rc, coldIdx);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                reg_global_clear_all(&jc);
                bb_obj_clear(&jc);
                break;
            }

            case CH_OP_CALL_METHOD: {
                uint32_t callPcHere = pc;
                pc++;
                uint32_t ext = canon[pc];
                int useBb = bb_is_cached(&jc, rb);
                if (jc.lazyArgsActive && callPcHere == jc.lazyArgsCallPc) {
                    jit_emit_apply_arguments_fast(&jc, b, a, rb, ext & 0xFFFFu, ext >> 16, fm);
                } else {
                    int dstIsDead = jit_reg_is_dead_at(canon, codeLen, hasTry, pc + 1u, a);
                    jit_emit_call_method_pic(&jc, b, a, rb, rc, ext & 0xFFFFu, ext >> 16,
                                             jc.regGlobalIc[rb], jc.regPeekValid[rb], jc.regPeekSv[rb], useBb, dstIsDead, fm, vm);
                }
                kn_clr(&jc, a);
                reg_global_clear_all(&jc);
                jc.regPeekValid[a] = 0u;
                bb_obj_clear(&jc);
                bb_kill_reg(&jc, a);
                break;
            }

            case CH_OP_CONSTRUCT: {
                /* Speculative watermark-rollback constructor inlining + inline nursery alloc + direct fastEntry(+128)! */
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, jc.numRegs);
                e_load_reg(&jc.coldB, 3, rb);
                uint32_t argByteOff = (rb + 1u) * 8u;
                if (argByteOff <= 0xFFFu) e_add64_imm(&jc.coldB, 4, R_REGS, argByteOff);
                else { e_imm32(&jc.coldB, 4, argByteOff); e_add64_reg(&jc.coldB, 4, R_REGS, 4); }
                e_imm32(&jc.coldB, 5, rc);
                e_add64_imm(&jc.coldB, 6, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, construct));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                uint32_t ctorDoneBrs[32];
                uint32_t ctorDoneCnt = 0;
                int splitCtorDyn = 0;
                JitCtorCand cc;
                if (jc.hasInlineLeaf && jc.regPeekValid[rb] &&
                    jit_resolve_ctor_cand(vm, fm, fnId, jc.regPeekSv[rb], 0u, &cc) &&
                    (!cc.hasNested || jc.hasNestedInlineLeaf)) {
                    /* Atomic nursery watermark-rollback bail stub in coldB */
                    uint32_t ctorBailCold = jc.coldB.len;
                    e_ldr32(&jc.coldB, 9, R_SP, jc.inlineBaseOff + 152u);
                    e_str32(&jc.coldB, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_b_raw(&jc.coldB, (int32_t)coldIdx - (int32_t)jc.coldB.len);

                    uint32_t missBrs[32];
                    uint32_t missCnt = 0;
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    missBrs[missCnt++] = e_cbnz32_raw(b, 9, 0);
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                    missBrs[missCnt++] = e_cbnz32_raw(b, 9, 0);
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
                    e_cmp32_val(b, 9, cc.bakedEpoch, 10);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, padFast));
                    e_cmp32_val(b, 9, (uint32_t)vm->funcs[cc.wrapperFnId].pad1, 10);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);

                    e_load_reg(b, 0, rb);
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFDu, 10);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    e_mov32(b, 2, 0); /* w2 = clOff */
                    missBrs[missCnt++] = e_cbz32_raw(b, 2, 0);
                    e_add64_uxtw(b, 10, R_CAGE, 2, 0);
                    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 9); /* CH_FLAG_NON_CTOR */
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 3, cc.wrapperFnId, 9);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 5, 10, (uint32_t)offsetof(ChClosureCell, env)); /* w5 = protoOff */
                    missBrs[missCnt++] = e_cbz32_raw(b, 5, 0);

                    if (cc.isWrapper) {
                        /* Verify protoObj shape + init closure + Function.prototype.apply */
                        e_add64_uxtw(b, 11, R_CAGE, 5, 0);
                        e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9, CH_CELL_OBJECT);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                        e_cmp32_val(b, 9, cc.protoShape, 12);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        if (cc.initIsOverflow) {
                            e_ldr32(b, 11, 11, (uint32_t)offsetof(ChObjectCell, overflow));
                            missBrs[missCnt++] = e_cbz32_raw(b, 11, 0);
                            e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                            e_ldr32(b, 9, 11, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                            e_cmp32_val(b, 9, (uint32_t)cc.initSlot, 12);
                            missBrs[missCnt++] = e_bcond_raw(b, A64_LS, 0);
                            e_ldr32(b, 0, 11, (uint32_t)sizeof(ChSmallValueArrayCell) + (uint32_t)cc.initSlot * 4u);
                        } else {
                            e_ldr32(b, 0, 11, (uint32_t)sizeof(ChObjectCell) + (uint32_t)cc.initSlot * 4u);
                        }
                        e_and32_7(b, 9, 0);
                        e_cmp32_imm(b, 9, CH_STAG_CLOSURE);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_and32_not7(b, 15, 0); /* w15 = initClOff */
                        missBrs[missCnt++] = e_cbz32_raw(b, 15, 0);
                        e_add64_uxtw(b, 11, R_CAGE, 15, 0);
                        e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                        e_cmp32_val(b, 9, cc.initFnId, 12);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_ldr32(b, 9, 11, (uint32_t)offsetof(ChClosureCell, pad));
                        missBrs[missCnt++] = e_cbnz32_raw(b, 9, 0);
                        e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
                        e_tst32_0x40(b, 9); /* CH_FLAG_CLASS_CTOR */
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);

                        /* Verify Function.prototype.apply hasn't been monkey-patched */
                        e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, functionProto));
                        missBrs[missCnt++] = e_cbz32_raw(b, 11, 0);
                        e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                        e_ldr32(b, 9, 11, (uint32_t)offsetof(ChCellHeader, extra));
                        e_cmp32_val(b, 9, cc.fnProtoShape, 12);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_ldr32(b, 11, 11, (uint32_t)sizeof(ChObjectCell) + (uint32_t)cc.applySlot * 4u);
                        e_and32_7(b, 9, 11);
                        missBrs[missCnt++] = e_cbnz32_raw(b, 9, 0);
                        missBrs[missCnt++] = e_cbz32_raw(b, 11, 0);
                        e_add64_uxtw(b, 11, R_CAGE, 11, 0);
                        e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9, CH_CELL_NATIVE_FN);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_ldr8(b, 9, 11, (uint32_t)offsetof(ChCellHeader, flags));
                        e_tst32_0x80(b, 9);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                        e_ldr16(b, 9, 11, (uint32_t)offsetof(ChCellHeader, aux));
                        e_cmp32_imm(b, 9, CH_NATIVE_FAST_FN_APPLY);
                        missBrs[missCnt++] = e_bcond_raw(b, A64_NE, 0);
                    } else {
                        e_mov32(b, 15, 2); /* w15 = clOff for GET_UPVAL inside direct ctor */
                    }

                    /* Nursery space check BEFORE mutating nurseryPtr */
                    uint32_t cCap = (uint32_t)cc.ctorCap;
                    uint32_t cObjSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cCap * 4u + 7u) & ~7u);
                    e_ldr32(b, 6, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr)); /* w6 = origNurseryPtr */
                    e_add32_imm(b, 9, 6, cObjSize);
                    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9, 10);
                    missBrs[missCnt++] = e_bcond_raw(b, A64_HI, 0);

                    /* Save origNurseryPtr & commit newObj allocation */
                    e_str32(b, 6, R_SP, jc.inlineBaseOff + 152u);
                    e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add64_uxtw(b, 14, R_CAGE, 6, 0); /* x14 = newObjPtr */
                    uint64_t objHdr = (uint64_t)CH_CELL_OBJECT | ((uint64_t)cCap << 16);
                    e_imm64(b, 9, objHdr);
                    e_str64(b, 9, 14, 0);
                    e_str32(b, R_ZR, 14, (uint32_t)offsetof(ChObjectCell, overflow));
                    e_str32(b, 5, 14, (uint32_t)offsetof(ChObjectCell, proto));
                    uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                    e_imm64(b, 9, undef2);
                    uint32_t s = 0;
                    for (; s + 1u < cCap; s += 2u) {
                        e_str64(b, 9, 14, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                    }
                    if (s < cCap) {
                        e_str32(b, 9, 14, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                    }
                    e_mov32(b, 1, 6);
                    e_movk64(b, 1, 0xFFFEu, 3); /* x1 = newObj (thisVal) */

                    /* Inline constructor body (with atomic watermark rollback on any bailout!) */
                    jit_emit_inlined_leaf(&jc, b, vm, &vm->funcs[cc.initFnId], cc.initFnId,
                                          a, rb, rc, 0u, 0, ctorBailCold,
                                          jc.inlineBaseOff, 0, 0u, 0, 0u, 0u,
                                          1, cCap, (int)cc.returnThisOnly,
                                          ctorDoneBrs, &ctorDoneCnt);

                    uint32_t dynCtorCold = jc.coldB.len;
                    for (uint32_t mi = 0; mi < missCnt; mi++) {
                        jc_add_fixup(&jc, 0, missBrs[mi], FIX_BC19, TGT_COLD, dynCtorCold);
                    }
                    splitCtorDyn = 1;
                }

                JitBuf *cbC = splitCtorDyn ? &jc.coldB : b;
                uint8_t cStr = splitCtorDyn ? 1u : 0u;

                /* 1. Check !gcStress && !hasFuelLimit && aotDepth < CH_AOT_MAX_DEPTH */
                e_ldr32(cbC, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                uint32_t brGc = e_cbnz32_raw(cbC, 9, 0);
                jc_add_fixup(&jc, cStr, brGc, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(cbC, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                uint32_t brFu = e_cbnz32_raw(cbC, 9, 0);
                jc_add_fixup(&jc, cStr, brFu, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(cbC, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_cmp32_imm(cbC, 14, CH_AOT_MAX_DEPTH);
                uint32_t brDp = e_bcond_raw(cbC, A64_HS, 0);
                jc_add_fixup(&jc, cStr, brDp, FIX_BC19, TGT_COLD, coldIdx);

                /* 2. Check ctor is a constructible closure with cached cl.env proto */
                e_load_reg(cbC, 0, rb); /* x0 = ctor */
                e_lsr64(cbC, 9, 0, 48);
                e_cmp32_val(cbC, 9, 0xFFFDu, 10);
                uint32_t brNc = e_bcond_raw(cbC, A64_NE, 0);
                jc_add_fixup(&jc, cStr, brNc, FIX_BC19, TGT_COLD, coldIdx);
                e_mov32(cbC, 2, 0); /* w2 = clOff */
                uint32_t brClZ = e_cbz32_raw(cbC, 2, 0);
                jc_add_fixup(&jc, cStr, brClZ, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(cbC, 10, R_CAGE, 2, 0);
                e_ldr8(cbC, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(cbC, 9); /* CH_FLAG_NON_CTOR */
                uint32_t brNonCtor = e_bcond_raw(cbC, A64_NE, 0);
                jc_add_fixup(&jc, cStr, brNonCtor, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(cbC, 5, 10, (uint32_t)offsetof(ChClosureCell, env)); /* w5 = proto */
                uint32_t brNoEnv = e_cbz32_raw(cbC, 5, 0);
                jc_add_fixup(&jc, cStr, brNoEnv, FIX_BC19, TGT_COLD, coldIdx);

                /* 3. Check calleeFnId < numFuncs, pad1 == padFast, !DERIVED_CTOR, CH_FUNC_FLAG_JIT, ctorInlineCap <= 8 */
                e_ldr32(cbC, 3, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w3 = fnId */
                e_ldr32(cbC, 9, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
                e_cmp32(cbC, 3, 9);
                uint32_t brFid = e_bcond_raw(cbC, A64_HS, 0);
                jc_add_fixup(&jc, cStr, brFid, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(cbC, 11, R_VM, (uint32_t)offsetof(ChVmState, funcs));
                e_imm32(cbC, 12, (uint32_t)sizeof(ChFuncMeta));
                e_madd64(cbC, 11, 3, 12, 11); /* x11 = cfm */
                e_ldr16(cbC, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad1));
                e_ldr32(cbC, 10, R_VM, (uint32_t)offsetof(ChVmState, padFast));
                e_cmp32(cbC, 9, 10);
                uint32_t brP1 = e_bcond_raw(cbC, A64_NE, 0);
                jc_add_fixup(&jc, cStr, brP1, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr8(cbC, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad0));
                e_tst32_0x02(cbC, 9); /* CH_FUNC_FLAG_DERIVED_CTOR */
                uint32_t brDer = e_bcond_raw(cbC, A64_NE, 0);
                jc_add_fixup(&jc, cStr, brDer, FIX_BC19, TGT_COLD, coldIdx);
                e_tst32_0x80(cbC, 9); /* CH_FUNC_FLAG_JIT */
                uint32_t brNoJit = e_bcond_raw(cbC, A64_EQ, 0);
                jc_add_fixup(&jc, cStr, brNoJit, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(cbC, 16, 11, (uint32_t)offsetof(ChFuncMeta, aotFn));
                uint32_t brNoFn = e_cbz64_raw(cbC, 16, 0);
                jc_add_fixup(&jc, cStr, brNoFn, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(cbC, 9, 11, (uint32_t)offsetof(ChFuncMeta, ctorInlineCap));
                e_cmp32_imm(cbC, 9, CH_CTOR_INLINE_DEFAULT);
                uint32_t brBigCap = e_bcond_raw(cbC, A64_HI, 0);
                jc_add_fixup(&jc, cStr, brBigCap, FIX_BC19, TGT_COLD, coldIdx);

                /* 4. Check frame/reg bounds and nursery space (48 bytes for cap=8) BEFORE mutating nurseryPtr! */
                e_imm32(cbC, 12, (uint32_t)sizeof(ChCallFrame));
                e_add64_reg(cbC, 12, R_FP, 12); /* x12 = nxt */
                e_ldr64(cbC, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
                e_cmp64(cbC, 12, 9);
                uint32_t brFr = e_bcond_raw(cbC, A64_HS, 0);
                jc_add_fixup(&jc, cStr, brFr, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(cbC, 4, 11, (uint32_t)offsetof(ChFuncMeta, numRegs));
                uint32_t callerRegBytes = jc.numRegs * 8u;
                if (callerRegBytes <= 0xFFFu) e_add64_imm(cbC, 13, R_REGS, callerRegBytes);
                else { e_imm32(cbC, 13, callerRegBytes); e_add64_reg(cbC, 13, R_REGS, 13); }
                e_add64_uxtw(cbC, 9, 13, 4, 3);
                e_ldr64(cbC, 10, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
                e_cmp64(cbC, 9, 10);
                uint32_t brRg = e_bcond_raw(cbC, A64_HI, 0);
                jc_add_fixup(&jc, cStr, brRg, FIX_BC19, TGT_COLD, coldIdx);
                if (rc > 0u) {
                    e_cmp32_val(cbC, 4, rc, 9);
                    uint32_t brAr = e_bcond_raw(cbC, A64_LO, 0);
                    jc_add_fixup(&jc, cStr, brAr, FIX_BC19, TGT_COLD, coldIdx);
                }

                const uint32_t ctorObjSize = (uint32_t)(sizeof(ChObjectCell) + CH_CTOR_INLINE_DEFAULT * 4u); /* 48 */
                e_ldr32(cbC, 6, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr)); /* w6 = objOff */
                e_add32_imm(cbC, 9, 6, ctorObjSize);
                e_ldr32(cbC, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                e_cmp32(cbC, 9, 10);
                uint32_t brOom = e_bcond_raw(cbC, A64_HI, 0);
                jc_add_fixup(&jc, cStr, brOom, FIX_BC19, TGT_COLD, coldIdx);

                /* 5. Commit nursery alloc & initialize ChObjectCell(cap=8, proto=cl.env) */
                e_str32(cbC, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add64_uxtw(cbC, 10, R_CAGE, 6, 0);
                uint64_t objHdr = (uint64_t)CH_CELL_OBJECT | ((uint64_t)CH_CTOR_INLINE_DEFAULT << 16);
                e_imm64(cbC, 9, objHdr);
                e_str64(cbC, 9, 10, 0);
                e_str32(cbC, R_ZR, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                e_str32(cbC, 5, 10, (uint32_t)offsetof(ChObjectCell, proto));
                uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                e_imm64(cbC, 9, undef2);
                for (uint32_t s = 0; s < CH_CTOR_INLINE_DEFAULT; s += 2u) {
                    e_str64(cbC, 9, 10, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                }
                e_mov32(cbC, 1, 6);
                e_movk64(cbC, 1, 0xFFFEu, 3); /* x1 = newObj (thisVal) */

                /* 6. Copy args + fill remaining callee regs with UNDEFINED */
                for (uint32_t k = 0; k < rc; k++) {
                    e_load_reg(cbC, 9, rb + 1u + k);
                    e_str64(cbC, 9, 13, k * 8u);
                }
                e_imm32(cbC, 9, rc);
                e_cmp32(cbC, 9, 4);
                uint32_t brFillSkip = e_bcond_raw(cbC, A64_HS, 0);
                uint32_t fillLoop = cbC->len;
                e_str64_idx(cbC, R_UNDEF, 13, 9);
                e_add32_imm(cbC, 9, 9, 1);
                e_cmp32(cbC, 9, 4);
                e_bcond_raw(cbC, A64_LO, (int32_t)fillLoop - (int32_t)cbC->len);
                patch_b19_local(cbC, brFillSkip, cbC->len);

                /* 7. Populate nxt frame & call fastEntry(+128) directly! */
                e_str64(cbC, 13, 12, (uint32_t)offsetof(ChCallFrame, regs));
                if (argByteOff <= 0xFFFu) e_add64_imm(cbC, 9, R_REGS, argByteOff);
                else { e_imm32(cbC, 9, argByteOff); e_add64_reg(cbC, 9, R_REGS, 9); }
                e_str64(cbC, 9, 12, (uint32_t)offsetof(ChCallFrame, argPtr));
                e_str32(cbC, 3, 12, (uint32_t)offsetof(ChCallFrame, fnId));
                e_str32(cbC, 2, 12, (uint32_t)offsetof(ChCallFrame, closure));
                e_str64(cbC, 1, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
                e_str64(cbC, 0, 12, (uint32_t)offsetof(ChCallFrame, newTarget));
                e_imm32(cbC, 9, rc);
                e_str16(cbC, 9, 12, (uint32_t)offsetof(ChCallFrame, argc));
                e_str8(cbC, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, tryDepth));
                e_str32(cbC, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, pad));

                e_str64(cbC, 12, R_VM, (uint32_t)offsetof(ChVmState, fp));
                e_add32_imm(cbC, 14, 14, 1);
                e_str32(cbC, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

                e_add64_imm(cbC, 16, 16, CH_JIT_FAST_ENTRY_BYTES);
                e_mov64(cbC, 0, 12);
                e_mov64(cbC, 1, 13);
                e_blr(cbC, 16);

                /* Reload potentially GC-relocated instVal from nxt->thisVal BEFORE popping vm->fp! */
                e_imm32(cbC, 12, (uint32_t)sizeof(ChCallFrame));
                e_add64_reg(cbC, 12, R_FP, 12);
                e_ldr64(cbC, 10, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
                e_ldr32(cbC, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_sub32_imm(cbC, 14, 14, 1);
                e_str32(cbC, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_str64(cbC, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

                e_check_status_cold(&jc, cbC, cStr);
                /* If ctor returned object (0xFFFE) or closure (0xFFFD), use retVal; else use instVal (x10) */
                e_lsr64(cbC, 9, 1, 48);
                e_cmp32_val(cbC, 9, 0xFFFEu, 11);
                uint32_t brRetObj = e_bcond_raw(cbC, A64_EQ, 0);
                e_cmp32_val(cbC, 9, 0xFFFDu, 11);
                uint32_t brRetCl = e_bcond_raw(cbC, A64_EQ, 0);
                e_mov64(cbC, 1, 10);
                patch_b19_local(cbC, brRetObj, cbC->len);
                patch_b19_local(cbC, brRetCl, cbC->len);
                e_store_reg(cbC, 1, a);
                uint32_t brDynCtorBack = splitCtorDyn ? e_b_raw(cbC, 0) : 0u;
                uint32_t ctorEndOff = b->len;
                for (uint32_t di = 0; di < ctorDoneCnt; di++) patch_b26_local(b, ctorDoneBrs[di], ctorEndOff);
                if (splitCtorDyn) jc_add_fixup(&jc, 1, brDynCtorBack, FIX_B26, TGT_MAIN, ctorEndOff);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, ctorEndOff);
                kn_clr(&jc, a);
                reg_global_clear_all(&jc);
                jc.regPeekValid[a] = 0u;
                bb_obj_clear(&jc);
                break;
            }

            case CH_OP_TYPEOF:
                e_mov64(b, 0, R_VM);
                e_load_reg(b, 1, rb);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, typeOf));
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                break;

            case CH_OP_RET:
                e_load_reg(b, 1, a);
                e_movz32(b, 0, CH_DISPATCH_OK, 0);
                {
                    uint32_t brDone = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brDone, FIX_B26, TGT_RET_EPIL, 0);
                }
                kn_clear_all(&jc);
                bb_clear_all(&jc);
                break;

            case CH_OP_THROW:
                e_load_reg(b, 9, a);
                e_str64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, exception));
                if (hasTry) {
                    uint32_t brUnw = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brUnw, FIX_B26, TGT_UNWIND, 0);
                } else {
                    e_movz32(b, 0, CH_DISPATCH_THROW, 0);
                    uint32_t brErr = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brErr, FIX_B26, TGT_RET_EPIL, 0);
                }
                kn_clear_all(&jc);
                bb_clear_all(&jc);
                break;

            case CH_OP_ENTER_TRY: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                e_ldr8(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                e_cmp32_imm(b, 9, CH_MAX_TRY_DEPTH);
                uint32_t brFull = e_bcond_raw(b, A64_HS, 0);
                e_add32_imm(b, 10, 9, 1);
                e_str8(b, 10, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, frames));
                e_sub64_reg(b, 11, R_FP, 11);
                e_lsl64_2(b, 11, 11);
                e_ldr64(b, 12, R_VM, (uint32_t)offsetof(ChVmState, tryStacks));
                e_add64_reg(b, 11, 12, 11);
                e_add64_uxtw(b, 11, 11, 9, 3);
                e_imm32(b, 12, targetPc);
                e_str32(b, 12, 11, (uint32_t)offsetof(ChTryHandler, catchPc));
                e_imm32(b, 12, a);
                e_str8(b, 12, 11, (uint32_t)offsetof(ChTryHandler, excReg));
                patch_b19_local(b, brFull, b->len);
                break;
            }

            case CH_OP_LEAVE_TRY: {
                e_ldr8(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                uint32_t brZero = e_cbz32_raw(b, 9, 0);
                e_sub32_imm(b, 9, 9, 1);
                e_str8(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                patch_b19_local(b, brZero, b->len);
                break;
            }

            case CH_OP_LOAD_THIS:
                if (rb == 3u) {
                    e_ldr64(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, newTarget));
                    e_store_reg(b, 0, a);
                    bb_kill_reg(&jc, a);
                } else if (rb == 2u) {
                    e_ldr32(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_movk64(b, 0, 0xFFFDu, 3);
                    e_store_reg(b, 0, a);
                    bb_kill_reg(&jc, a);
                } else if (rb != 0u) {
                    e_ldr64(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, thisVal));
                    e_store_reg(b, 0, a);
                    bb_kill_reg(&jc, a);
                    bb_set_this(&jc, a);
                } else {
                    uint32_t coldIdx = jc.coldB.len;
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_mov64(&jc.coldB, 1, R_FP);
                    e_add64_imm(&jc.coldB, 2, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, loadThisSloppy));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    uint32_t brBack = e_b_raw(&jc.coldB, 0);

                    e_ldr64(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, thisVal));
                    uint32_t brSkipSloppy = 0;
                    int canSkipSloppy = (jc.hasBbObjCache && jc.bbObjIsThis);
                    if (canSkipSloppy) {
                        brSkipSloppy = e_cbnz64_raw(b, 21, 0);
                    }
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                    e_cmp32_val(b, 9, 0xFFFDu, 10);
                    uint32_t brCold = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_BC19, TGT_COLD, coldIdx);
                    patch_b19_local(b, brObj, b->len);
                    if (canSkipSloppy) patch_b19_local(b, brSkipSloppy, b->len);
                    e_store_reg(b, 0, a);
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                    bb_kill_reg(&jc, a);
                    bb_set_this(&jc, a);
                }
                kn_clr(&jc, a);
                break;

            case CH_OP_INSTANCEOF: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_load_reg(&jc.coldB, 1, rb);
                e_load_reg(&jc.coldB, 2, rc);
                e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, instanceOf));
                e_check_status_cold(&jc, &jc.coldB, 1);
                e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                e_store_reg(&jc.coldB, 0, a);
                uint32_t brBack = e_b_raw(&jc.coldB, 0);

                e_load_reg(b, 0, rb);
                e_load_reg(b, 1, rc);
                uint32_t tBrs[4], fBrs[4], tCnt = 0, fCnt = 0;
                e_emit_instanceof_test(&jc, b, coldIdx, tBrs, &tCnt, fBrs, &fCnt);
                uint32_t tBlk = b->len;
                for (uint32_t k = 0; k < tCnt; k++) patch_b26_local(b, tBrs[k], tBlk);
                e_imm64(b, 0, CH_ETAG_TRUE);
                e_store_reg(b, 0, a);
                uint32_t brDone = e_b_raw(b, 0);
                uint32_t fBlk = b->len;
                for (uint32_t k = 0; k < fCnt; k++) patch_b26_local(b, fBrs[k], fBlk);
                e_imm64(b, 0, CH_ETAG_FALSE);
                e_store_reg(b, 0, a);
                uint32_t doneBlk = b->len;
                patch_b26_local(b, brDone, doneBlk);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, doneBlk);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_SET_PROTO:
                e_mov64(b, 0, R_VM);
                e_load_reg(b, 1, a);
                e_load_reg(b, 2, rb);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, setProto));
                e_check_status_cold(&jc, b, 0);
                bb_obj_clear(&jc);
                break;

            case CH_OP_SUPER_INIT:
                e_mov64(b, 0, R_VM);
                e_load_reg(b, 1, rb);
                e_load_reg(b, 2, rc);
                e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, superInit));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                bb_obj_clear(&jc);
                break;

            case CH_OP_LOAD_ARGUMENTS:
                if ((jc.lazyArgsActive && pc == jc.lazyArgsDefPc) ||
                    (jc.virtArgsActive && pc == jc.virtArgsDefPc)) {
                    /* Only defer arguments allocation when fp->argPtr does NOT alias fp->regs;
                     * if it aliases fp->regs (e.g. Swift callLocked with extra == 0), materialize now! */
                    uint32_t matCold = jc.coldB.len;
                    e_mov64(&jc.coldB, 0, R_VM);
                    e_mov64(&jc.coldB, 1, R_FP);
                    e_imm32(&jc.coldB, 2, bx);
                    e_add64_imm(&jc.coldB, 3, R_SP, jc.scratch0Off);
                    e_call_helper(&jc.coldB, (uint32_t)offsetof(ChJitHelpers, loadArguments));
                    e_check_status_cold(&jc, &jc.coldB, 1);
                    e_ldr64(&jc.coldB, 0, R_SP, jc.scratch0Off);
                    e_store_reg(&jc.coldB, 0, a);
                    uint32_t brMatBack = e_b_raw(&jc.coldB, 0);

                    e_ldr64(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, argPtr));
                    e_cmp64(b, 9, R_REGS);
                    uint32_t brAlias = e_bcond_raw(b, A64_EQ, 0);
                    jc_add_fixup(&jc, 0, brAlias, FIX_BC19, TGT_COLD, matCold);
                    e_store_reg(b, R_UNDEF, a);
                    jc_add_fixup(&jc, 1, brMatBack, FIX_B26, TGT_MAIN, b->len);
                } else {
                    e_mov64(b, 0, R_VM);
                    e_mov64(b, 1, R_FP);
                    e_imm32(b, 2, bx);
                    e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                    e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, loadArguments));
                    e_check_status_cold(&jc, b, 0);
                    e_ldr64(b, 0, R_SP, jc.scratch0Off);
                    e_store_reg(b, 0, a);
                }
                kn_clr(&jc, a);
                break;

            case CH_OP_SWITCH_INT: {
                uint32_t range = bx;
                uint32_t total = 3u + range;
                uint32_t basePc = pc + total;
                int32_t minVal = 0, defRel = 0;
                memcpy(&minVal, &canon[pc + 1u], 4);
                memcpy(&defRel, &canon[pc + 2u], 4);
                e_load_reg(b, 0, a);
                e_imm32(b, 1, (uint32_t)minVal);
                e_imm32(b, 2, range);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, switchInt));
                /* x0 = slot in [0, range] (range = default); dispatch via 4-byte B jump table */
                e_adr(b, 9, 12);
                e_add64_lsl2(b, 9, 9, 0);
                e_br(b, 9);
                for (uint32_t si = 0; si < range; si++) {
                    int32_t rel = 0;
                    memcpy(&rel, &canon[pc + 3u + si], 4);
                    uint32_t br = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, br, FIX_B26, TGT_PC, basePc + (uint32_t)rel);
                }
                {
                    uint32_t brDef = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brDef, FIX_B26, TGT_PC, basePc + (uint32_t)defRel);
                }
                kn_clear_all(&jc);
                bb_obj_clear(&jc);
                pc += total - 1u;
                break;
            }

            case CH_OP_SWITCH_STR: {
                uint32_t log2Sz = bx;
                uint32_t sz = 1u << log2Sz;
                uint32_t total = 2u + (sz << 1);
                uint32_t basePc = pc + total;
                int32_t defRel = 0;
                memcpy(&defRel, &canon[pc + 1u], 4);
                e_mov64(b, 0, R_VM);
                e_mov64(b, 1, R_FP);
                e_load_reg(b, 2, a);
                e_imm64(b, 3, (uint64_t)(uintptr_t)&fm->code[pc + 1u]);
                e_imm32(b, 4, log2Sz);
                e_add64_imm(b, 5, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, switchStr));
                e_check_status_cold(&jc, b, 0);
                e_ldr32(b, 0, R_SP, jc.scratch0Off);
                e_adr(b, 9, 12);
                e_add64_lsl2(b, 9, 9, 0);
                e_br(b, 9);
                for (uint32_t si = 0; si < sz; si++) {
                    uint32_t tgtPc = basePc + (uint32_t)defRel;
                    if (canon[pc + 2u + (si << 1)] != 0xFFFFFFFFu) {
                        int32_t rel = 0;
                        memcpy(&rel, &canon[pc + 3u + (si << 1)], 4);
                        tgtPc = basePc + (uint32_t)rel;
                    }
                    uint32_t br = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, br, FIX_B26, TGT_PC, tgtPc);
                }
                {
                    uint32_t brDef = e_b_raw(b, 0);
                    jc_add_fixup(&jc, 0, brDef, FIX_B26, TGT_PC, basePc + (uint32_t)defRel);
                }
                kn_clear_all(&jc);
                bb_obj_clear(&jc);
                pc += total - 1u;
                break;
            }

            default:
                jc.fail = 1;
                break;
        }
        pc++;
    }

    /* Fall-through return undefined */
    jc.pcOff[codeLen] = b->len;
    genericPcOff[codeLen] = b->len;
    e_mov64(b, 1, R_UNDEF);
    e_movz32(b, 0, CH_DISPATCH_OK, 0);
    {
        uint32_t brEnd = e_b_raw(b, 0);
        jc_add_fixup(&jc, 0, brEnd, FIX_B26, TGT_RET_EPIL, 0);
    }

    /* Resolve promoted-loop bailout cold->genericPcOff fixups */
    for (uint32_t i = 0; i < genericFixCount; i++) {
        uint32_t coldWordIdx = genericFixups[i * 2u];
        uint32_t targetPc = genericFixups[i * 2u + 1u];
        if (targetPc > codeLen || genericPcOff[targetPc] == 0xFFFFFFFFu) {
            jc.fail = 1;
            break;
        }
        jc_add_fixup(&jc, 1, coldWordIdx, FIX_B26, TGT_MAIN, genericPcOff[targetPc]);
    }

    /* Concatenate mainB + coldB and apply all fixups */
    int32_t compiledOk = 0;
    if (!jc.fail && !jc.mainB.oom && !jc.coldB.oom) {
        const uint32_t mainLen = jc.mainB.len;
        const uint32_t totalWords = mainLen + jc.coldB.len;
        uint32_t *finalWords = (uint32_t *)malloc((size_t)totalWords * 4u);
        if (finalWords != NULL) {
            memcpy(finalWords, jc.mainB.words, (size_t)mainLen * 4u);
            memcpy(finalWords + mainLen, jc.coldB.words, (size_t)jc.coldB.len * 4u);

            int patchOk = 1;
            for (uint32_t i = 0; i < jc.fixLen; i++) {
                JitFixup fx = jc.fixups[i];
                uint32_t srcWord = (fx.srcStream == 0u) ? fx.srcIdx : (mainLen + fx.srcIdx);
                uint32_t dstWord = 0;
                if (fx.targetKind == TGT_PC) {
                    if (fx.targetId > codeLen || jc.pcOff[fx.targetId] == 0xFFFFFFFFu) { patchOk = 0; break; }
                    dstWord = jc.pcOff[fx.targetId];
                } else if (fx.targetKind == TGT_COLD) {
                    dstWord = mainLen + fx.targetId;
                } else if (fx.targetKind == TGT_MAIN) {
                    dstWord = fx.targetId;
                } else if (fx.targetKind == TGT_RET_EPIL) {
                    dstWord = mainLen + jc.retEpilColdIdx;
                } else if (fx.targetKind == TGT_UNWIND) {
                    dstWord = mainLen + jc.unwindColdIdx;
                } else {
                    patchOk = 0; break;
                }
                int32_t disp = (int32_t)dstWord - (int32_t)srcWord;
                if (fx.fixKind == FIX_B26) {
                    if (disp < -(1 << 25) || disp >= (1 << 25)) { patchOk = 0; break; }
                    finalWords[srcWord] = (finalWords[srcWord] & ~0x03FFFFFFu) | ((uint32_t)disp & 0x03FFFFFFu);
                } else {
                    if (disp < -(1 << 18) || disp >= (1 << 18)) { patchOk = 0; break; }
                    finalWords[srcWord] = (finalWords[srcWord] & ~((uint32_t)0x7FFFFu << 5)) | (((uint32_t)disp & 0x7FFFFu) << 5);
                }
            }

            if (patchOk) {
                if (hasTry && catchTable != NULL) {
                    for (uint32_t p = 0; p < codeLen; p++) {
                        if (jc.pcOff[p] != 0xFFFFFFFFu) catchTable[p] = jc.pcOff[p] * 4u;
                    }
                }
                uint8_t *codePtr = ch_jit_commit_code(jst, finalWords, totalWords);
                if (codePtr != NULL) {
                    if (hasTry) {
                        uint64_t fnAddr = (uint64_t)(uintptr_t)codePtr;
                        uint32_t patchWordIdx = mainLen + unwindTableImmFix;
                        uint32_t patchInsns[4];
                        patchInsns[0] = 0xD2800000u | (0u << 21) | ((uint32_t)(fnAddr & 0xFFFFu) << 5) | 14u;
                        patchInsns[1] = 0xF2800000u | (1u << 21) | ((uint32_t)((fnAddr >> 16) & 0xFFFFu) << 5) | 14u;
                        patchInsns[2] = 0xF2800000u | (2u << 21) | ((uint32_t)((fnAddr >> 32) & 0xFFFFu) << 5) | 14u;
                        patchInsns[3] = 0xF2800000u | (3u << 21) | ((uint32_t)((fnAddr >> 48) & 0xFFFFu) << 5) | 14u;
#if defined(__APPLE__)
                        pthread_jit_write_protect_np(0);
                        memcpy(codePtr + (size_t)patchWordIdx * 4u, patchInsns, sizeof(patchInsns));
                        pthread_jit_write_protect_np(1);
                        sys_icache_invalidate(codePtr + (size_t)patchWordIdx * 4u, sizeof(patchInsns));
#else
                        size_t pageSz = 4096u;
                        uintptr_t pAddr = (uintptr_t)(codePtr + (size_t)patchWordIdx * 4u) & ~(pageSz - 1u);
                        size_t span = ((uintptr_t)(codePtr + (size_t)(patchWordIdx + 4u) * 4u) - pAddr + pageSz - 1u) & ~(pageSz - 1u);
                        mprotect((void *)pAddr, span, PROT_READ | PROT_WRITE);
                        memcpy(codePtr + (size_t)patchWordIdx * 4u, patchInsns, sizeof(patchInsns));
                        mprotect((void *)pAddr, span, PROT_READ | PROT_EXEC);
                        __builtin___clear_cache((char *)(codePtr + (size_t)patchWordIdx * 4u),
                                                (char *)(codePtr + (size_t)(patchWordIdx + 4u) * 4u));
#endif
                    }
                    ChAotFn compiledFn = NULL;
                    memcpy(&compiledFn, &codePtr, sizeof(compiledFn));
                    fm->aotFn = compiledFn;
                    fm->pad0 |= (uint8_t)CH_FUNC_FLAG_JIT;
                    jst->compiledCount++;
                    compiledOk = 1;
                }
            }
            free(finalWords);
        }
    }

    jst->compileDepth--;
    free(canon);
    free(isTarget);
    free(jc.pcOff);
    free(genericPcOff);
    free(jc.fixups);
    jb_free(&jc.mainB);
    jb_free(&jc.coldB);
    return compiledOk;
}

/* -------------------------------------------------------------------------
 * Public C Lifecycle & Tier-Up Hook
 * ------------------------------------------------------------------------- */

int32_t chamois_jit_is_supported(void) { return 1; }

void chamois_jit_init(ChVmState *vm) {
    if (!vm || vm->jitState != NULL) return;
    vm->jitState = calloc(1, sizeof(ChJitState));
}

void chamois_jit_destroy(ChVmState *vm) {
    if (!vm || vm->jitState == NULL) return;
    ChJitState *st = (ChJitState *)vm->jitState;
    ch_jit_free_chunks(st);
    free(st->hotness);
    free(st);
    vm->jitState = NULL;
}

void chamois_jit_reset(ChVmState *vm) {
    if (!vm) return;
    if (vm->funcs != NULL) {
        for (uint32_t i = 0; i < vm->numFuncs; i++) {
            if ((vm->funcs[i].pad0 & CH_FUNC_FLAG_JIT) != 0u) {
                vm->funcs[i].aotFn = NULL;
                vm->funcs[i].pad0 &= (uint8_t)~CH_FUNC_FLAG_JIT;
            }
        }
    }
    if (vm->jitState != NULL) {
        ChJitState *st = (ChJitState *)vm->jitState;
        ch_jit_free_chunks(st);
        if (st->hotness != NULL) {
            memset(st->hotness, 0, (size_t)st->hotnessCap * sizeof(uint16_t));
        }
        st->compiledCount = 0;
    }
}

void chamois_jit_record_event(ChVmState *vm, uint32_t fnId, uint32_t eventKind) {
    if (!vm || !vm->jitEnabled || !vm->jitState || fnId >= vm->numFuncs) return;
    CH_MARK_DIRECT_UNSTAMPED(vm);
    /* JIT code does not report debugger events, so no function is compiled while a debugger is
     * on. A function that was compiled before stays compiled. */
    if ((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u) return;
    ChJitState *st = (ChJitState *)vm->jitState;
    ChFuncMeta *fm = &vm->funcs[fnId];
    if (fm->aotFn != NULL) return;
    if ((fm->pad0 & CH_FUNC_FLAG_COLD) != 0u) return;
    if (fm->code == NULL || fm->codeLen == 0u) return;
    if (fm->code == chamois_interp_prep_stub_ptr() || fm->code == chamois_interp_empty_code_ptr()) return;
    if (fm->numIcs > 0u && fm->ics == NULL) return;

    if (fnId >= st->hotnessCap) {
        uint32_t newCap = st->hotnessCap ? st->hotnessCap * 2u : 256u;
        while (newCap <= fnId) newCap *= 2u;
        uint16_t *nh = (uint16_t *)realloc(st->hotness, (size_t)newCap * sizeof(uint16_t));
        if (!nh) return;
        memset(nh + st->hotnessCap, 0, (size_t)(newCap - st->hotnessCap) * sizeof(uint16_t));
        st->hotness = nh;
        st->hotnessCap = newCap;
    }

    uint16_t h = st->hotness[fnId];
    if (h == CH_JIT_HOT_DONE) return;
    uint32_t step = (eventKind == CH_DEBUG_EVENT_LOOP) ? 4u : 1u;
    uint32_t next = (uint32_t)h + step;
    uint32_t thresh = vm->jitThreshold != 0u ? vm->jitThreshold : CH_JIT_DEFAULT_THRESHOLD;
    if (next < thresh) {
        st->hotness[fnId] = (uint16_t)next;
        return;
    }
    st->hotness[fnId] = CH_JIT_HOT_DONE;
    (void)chamois_jit_compile_fn(vm, fnId);
}

#endif /* CH_JIT_ACTIVE */
