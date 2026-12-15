/*
 * Chamois Opt-In ARM64 Runtime JIT (Sources/CChamoisABI/JIT.c)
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
#define CH_JIT_DEFAULT_THRESHOLD 16u
#define CH_JIT_MAX_CODE_LEN      4096u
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

static int32_t jit_h_get_prop(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal) {
    uint32_t accFn = 0;
    int hit = ch_aot_get_prop_mega(vm, fp, vm->cageBase, vm->picEpoch, obj, atomId, ic, outVal, &accFn);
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

static int32_t jit_h_set_cl_upval(ChVmState *vm, uint64_t clVal, uint32_t idx, uint64_t val) {
    uint32_t sv = 0;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        int32_t st = ch_slow_box_double(vm, ch_u64_to_f64(val), &sv);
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
    uint32_t off = ch_as_ptr(cellVal);
    if (checkTdz) {
        uint32_t prev = 0;
        memcpy(&prev, vm->cageBase + off + offsetof(ChUpvalCell, slot), 4);
        if (__builtin_expect(prev == CH_SV_EMPTY, 0)) {
            uint64_t dummy = CH_ETAG_UNDEFINED;
            return ch_slow_get_global(vm, 0xffffffffu, NULL, &dummy);
        }
    }
    uint32_t sv = 0;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) {
        int32_t st = ch_slow_box_double(vm, ch_u64_to_f64(val), &sv);
        if (st != CH_DISPATCH_OK) return st;
        off = ch_as_ptr(cellVal);
    }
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
    return vm->aotHelpers->callGeneric(vm, fp, nregs, callee, thisVal, args, argc, outRet);
}

static int32_t jit_h_call_method(
    ChVmState *vm, ChCallFrame *fp, uint32_t nregs,
    uint64_t thisVal, uint32_t atomId, ChPic4 *ic, const uint64_t *args, uint32_t argc, uint64_t *outRet
) {
    uint64_t callee = CH_ETAG_UNDEFINED;
    uint32_t accFn = 0;
    int hit = ch_aot_get_method_mega(vm, fp, vm->cageBase, vm->picEpoch, thisVal, atomId, ic, &callee, &accFn);
    if (__builtin_expect(hit != 1, 0)) {
        int32_t st = vm->aotHelpers->getPropSlow(vm, fp, hit, thisVal, atomId, ic, accFn, &callee);
        if (st != CH_DISPATCH_OK) return st;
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
} JitBuf;

static void jb_init(JitBuf *b, uint32_t cap) {
    b->words = (uint32_t *)malloc((size_t)cap * 4u);
    b->len = 0;
    b->cap = b->words ? cap : 0;
    b->oom = b->words ? 0 : 1;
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
#define JIT_MAX_PROMO_REGS   20u
#define JIT_MAX_INT_PROMO    10u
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

/* 10 caller-saved GP registers used for promoted int64_t scalars in Tier A loops */
static const uint8_t kJitIntPromoRegs[JIT_MAX_INT_PROMO] = {
    2, 3, 4, 5, 6, 7, 8, 11, 12, 13
};

/* 21 caller-saved FP registers used for promoted double scalars in Tier B loops (ZERO callee saves!) */
static const uint8_t kJitDblPromoRegs[21] = {
    3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
};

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
    int usesConsts;
    int hasIntLoop;
    int hasDoubleLoop;
    int hasLoopOpt;
    int hasTry;
    int fail;
    /* Per-basic-block known-number bitset (256 regs) */
    uint64_t knownNum[4];
} JitCtx;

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
static inline void e_lsl64_3(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD37DF000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_35(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD35D7000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sxtw(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0x93407C00u | ((rn & 31u) << 5) | (rd & 31u));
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
static inline void e_fneg(JitBuf *b, uint32_t dd, uint32_t dn)              { jb_emit(b, 0x1E614000u | ((dn & 31u) << 5) | (dd & 31u)); }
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
            jc_add_fixup(jc, 0, brNeedWb, FIX_BC19, TGT_COLD, coldFailIdx);
            patch_b19_local(b, brCNurs, b->len);
        }
        e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
        uint32_t brStress = e_cbnz32_raw(b, 9, 0);
        jc_add_fixup(jc, 0, brStress, FIX_BC19, TGT_COLD, coldFailIdx);
        e_ldr32(b, 2, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add32_imm(b, 9, 2, (uint32_t)sizeof(ChBoxedDoubleCell));
        e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
        e_cmp32(b, 9, 11);
        uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
        jc_add_fixup(jc, 0, brOom, FIX_BC19, TGT_COLD, coldFailIdx);
        e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add64_uxtw(b, 9, R_CAGE, 2, 0);
        uint64_t hdrWord = (uint64_t)CH_CELL_BOXED_DOUBLE | ((uint64_t)boxFlags << 8);
        e_imm64(b, 11, hdrWord);
        e_str64(b, 11, 9, 0);
        e_str64(b, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        e_orr32_2(b, 2, 2);
        brDoneBox = e_b_raw(b, 0);
    } else {
        jc_add_fixup(jc, 0, brNonInt, FIX_BC19, TGT_COLD, coldFailIdx);
        jc_add_fixup(jc, 0, brRange, FIX_BC19, TGT_COLD, coldFailIdx);
    }

    patch_b19_local(b, brNotNum, b->len);
    e_lsr64(b, 9, 1, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 11);
    uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
    e_mov32(b, 2, 1);
    uint32_t brDoneObj = e_b_raw(b, 0);

    patch_b19_local(b, brNotObj, b->len);
    e_cmp32_val(b, 9, 0xFFFCu, 11);
    uint32_t brNotStr = e_bcond_raw(b, A64_NE, 0);
    e_orr32_1(b, 2, 1);
    uint32_t brDoneStr = e_b_raw(b, 0);

    patch_b19_local(b, brNotStr, b->len);
    e_cmp32_val(b, 9, 0xFFFDu, 11);
    uint32_t brNotCl = e_bcond_raw(b, A64_NE, 0);
    e_orr32_4(b, 2, 1);
    uint32_t brDoneCl = e_b_raw(b, 0);

    patch_b19_local(b, brNotCl, b->len);
    e_cmp32_val(b, 9, 0xFFFFu, 11);
    uint32_t brNotCell = e_bcond_raw(b, A64_NE, 0);
    e_add32_imm(b, 2, 1, CH_STAG_CELL); /* 8-byte aligned cell ptr -> +5 == |5 */
    uint32_t brDoneCell = e_b_raw(b, 0);

    patch_b19_local(b, brNotCell, b->len);
    e_cmp64(b, 1, R_UNDEF);
    uint32_t brNotUndef = e_bcond_raw(b, A64_NE, 0);
    e_movz32(b, 2, CH_SV_UNDEFINED, 0);
    uint32_t brDoneUndef = e_b_raw(b, 0);

    patch_b19_local(b, brNotUndef, b->len);
    e_imm64(b, 11, CH_ETAG_NULL);
    e_cmp64(b, 1, 11);
    uint32_t brNotNull = e_bcond_raw(b, A64_NE, 0);
    e_movz32(b, 2, CH_SV_NULL, 0);
    uint32_t brDoneNull = e_b_raw(b, 0);

    patch_b19_local(b, brNotNull, b->len);
    e_imm64(b, 11, CH_ETAG_FALSE);
    e_cmp64(b, 1, 11);
    uint32_t brNotFalse = e_bcond_raw(b, A64_NE, 0);
    e_movz32(b, 2, CH_SV_FALSE, 0);
    uint32_t brDoneFalse = e_b_raw(b, 0);

    patch_b19_local(b, brNotFalse, b->len);
    e_imm64(b, 11, CH_ETAG_TRUE);
    e_cmp64(b, 1, 11);
    uint32_t brNotTrue = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotTrue, FIX_BC19, TGT_COLD, coldFailIdx);
    e_movz32(b, 2, CH_SV_TRUE, 0);

    uint32_t doneIdx = b->len;
    patch_b26_local(b, brDoneSmi, doneIdx);
    if (allowBoxDouble) patch_b26_local(b, brDoneBox, doneIdx);
    patch_b26_local(b, brDoneObj, doneIdx);
    patch_b26_local(b, brDoneStr, doneIdx);
    patch_b26_local(b, brDoneCl, doneIdx);
    patch_b26_local(b, brDoneCell, doneIdx);
    patch_b26_local(b, brDoneUndef, doneIdx);
    patch_b26_local(b, brDoneNull, doneIdx);
    patch_b26_local(b, brDoneFalse, doneIdx);
}

static inline void e_pack_sv_noalloc(JitCtx *jc, JitBuf *b, uint32_t coldFailIdx) {
    e_pack_sv_inline(jc, b, coldFailIdx, 0, 0, 0xFFu);
}

/* Exact generational write-barrier guard for storing `sv` (in w2) into a container whose
 * header.flags is in `flagsReg`. Jumps to `coldFailIdx` ONLY when container is old-gen,
 * not already remembered, AND `sv` is a nursery heap pointer! Clobbers w9, w11. */
static void e_emit_wb_guard(JitCtx *jc, JitBuf *b, uint32_t flagsReg, uint32_t coldFailIdx) {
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
    e_ldr32(b, 11, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
    e_cmp32(b, 9, 11);
    uint32_t brNeedWb = e_bcond_raw(b, A64_LO, 0);
    jc_add_fixup(jc, 0, brNeedWb, FIX_BC19, TGT_COLD, coldFailIdx);
    uint32_t okIdx = b->len;
    patch_b19_local(b, brNurs, okIdx);
    patch_b19_local(b, brRem, okIdx);
    patch_b19_local(b, brSmi, okIdx);
    patch_b19_local(b, brImm, okIdx);
    patch_b19_local(b, brHost, okIdx);
    patch_b19_local(b, brNull, okIdx);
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
    /* 1. Check ch_is_closure(x0) */
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFDu, 10);
    uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 2. clOff = (uint32_t)x0; clPtr = cage + clOff; reject CH_FLAG_CLASS_CTOR */
    e_mov32(b, 2, 0);
    e_add64_uxtw(b, 10, R_CAGE, 2, 0);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9);
    uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 3. fnId < vm->numFuncs */
    e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra));
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
    e_cmp32(b, 3, 9);
    uint32_t br3 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, br3, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 4. cfm = vm->funcs + fnId * sizeof(ChFuncMeta) */
    e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, funcs));
    e_imm32(b, 12, (uint32_t)sizeof(ChFuncMeta));
    e_madd64(b, 11, 3, 12, 11);

    /* 5. Check cfm->pad1 == (uint16_t)vm->padFast and cfm->aotFn != NULL */
    e_ldr16(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad1));
    e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, padFast));
    e_cmp32(b, 9, 10);
    uint32_t br4 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, br4, FIX_BC19, TGT_COLD, coldCallIdx);

    e_ldr64(b, 16, 11, (uint32_t)offsetof(ChFuncMeta, aotFn));
    uint32_t br5 = e_cbz64_raw(b, 16, 0);
    jc_add_fixup(jc, 0, br5, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 6. Check vm->aotDepth < CH_AOT_MAX_DEPTH */
    e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
    e_cmp32_imm(b, 14, CH_AOT_MAX_DEPTH);
    uint32_t br6 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, br6, FIX_BC19, TGT_COLD, coldCallIdx);

    /* 7. nxt = fp + 1; check nxt < vm->frameEnd */
    e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
    e_add64_reg(b, 12, R_FP, 12);
    e_ldr64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
    e_cmp64(b, 12, 9);
    uint32_t br7 = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, br7, FIX_BC19, TGT_COLD, coldCallIdx);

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
    jc_add_fixup(jc, 0, br8, FIX_BC19, TGT_COLD, coldCallIdx);

    if (argc > 0u) {
        e_cmp32_val(b, 4, argc, 9);
        uint32_t brArity = e_bcond_raw(b, A64_LO, 0);
        jc_add_fixup(jc, 0, brArity, FIX_BC19, TGT_COLD, coldCallIdx);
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

    e_check_status_cold(jc, b, 0);
    e_store_reg(b, 1, dst);
}

/* -------------------------------------------------------------------------
 * Bytecode Analysis: Read Counts & Inner Numeric Loop Detection
 * ------------------------------------------------------------------------- */

static uint32_t jit_insn_words(uint32_t op) {
    switch (op) {
        case CH_OP_GET_PROP:
        case CH_OP_SET_PROP:
        case CH_OP_CALL_METHOD:
        case CH_OP_GET_GLOBAL:
        case CH_OP_SET_GLOBAL:
            return 2u;
        default:
            return 1u;
    }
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
            return (reg >= b) && (reg <= b + c + 1u);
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
        case CH_OP_NEW_OBJECT: case CH_OP_NEW_ARRAY: case CH_OP_GET_PROP:
        case CH_OP_GET_ELEM: case CH_OP_GET_LENGTH: case CH_OP_NEW_CLOSURE:
        case CH_OP_NEW_CELL: case CH_OP_LOAD_CELL: case CH_OP_GET_GLOBAL:
        case CH_OP_CALL: case CH_OP_CALL_THIS: case CH_OP_CALL_METHOD: case CH_OP_CONSTRUCT:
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
            p += jit_insn_words(op);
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
                            scan += jit_insn_words(sop);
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

                            /* Fused GET_UPVAL + LOAD_CELL (skip temp cell reg & collect invariant upval!) */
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
                                    written[dst] = 1; useScore[dst] += 2;
                                    p += 2u;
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
                            p += jit_insn_words(lop);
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
                        /* Classify Tier A (exact int64_t) vs Tier B (double):
                         * Use int64_t when no DIV/non-int const, <= 2 arrays, and loop uses bitwise,
                         * GET_LENGTH, or pure scalar math (m-loop, j7-u8-16m, Crypto am3/am4). */
                        int wantInt = (!hasDiv && !hasNonIntConst && info.numArrs <= 2u &&
                                       (hasBitwise || usesGetLength || !hasElemOp)) ? 1 : 0;
                        info.isIntLoop = (uint8_t)wantInt;
                        uint32_t poolSize = wantInt ? JIT_MAX_INT_PROMO : (usesGetLength ? 19u : 21u);
                        /* Reserve top pool regs for loop-invariant upvals (up to 4, keeping >= 6 regs for locals!) */
                        uint32_t maxUpv = (poolSize > 6u) ? (poolSize - 6u) : 0u;
                        if (maxUpv > numUpvalHoist) maxUpv = numUpvalHoist;
                        for (uint32_t u = 0; u < maxUpv; u++) {
                            uint32_t idx = poolSize - 1u - u;
                            info.upvals[u].upvalIdx = upvalIdxList[u];
                            info.upvals[u].isCell = upvalIsCellList[u];
                            info.upvals[u].hwReg = wantInt ? kJitIntPromoRegs[idx] : kJitDblPromoRegs[idx];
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
                            info.regToD[bestR] = wantInt ? (int8_t)kJitIntPromoRegs[slot] : (int8_t)kJitDblPromoRegs[slot];
                            info.promoRegs[slot] = (uint8_t)bestR;
                            /* Exact CFG liveness at loop header guarantees spilling on early exit/bailout
                             * NEVER clobbers a pre-loop value! */
                            info.promoLiveIn[slot] = (uint8_t)!jit_reg_is_dead_at(canon, codeLen, hasTry, hdrPc, bestR);
                            info.promoDirty[slot] = written[bestR];
                            info.numPromo++;
                        }
                        if (info.numPromo >= 2u || info.numArrs >= 1u) {
                            outLoops[count++] = info;
                        }
                    }
                }
            }
        }
        backPc += jit_insn_words(op);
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
 *   x2, x3, x4, x5, x6, x7, x8, x11, x12, x13 = up to 10 promoted int64_t regs
 *   x24 = arr0 ptr, w14 = arr0 len, w16 = arr0 kind
 *   x21 = arr1 ptr, w15 = arr1 len, w17 = arr1 kind
 *   Scratches ONLY: x0, x1, x9, x10, d0, d1!
 *   Invariant: every promoted int64_t reg is ALWAYS in [-2^52, 2^52 - 1] (exact IEEE-754 double)
 *              and never -0.0; arithmetic checks range into x0 BEFORE mutating destination!
 * ------------------------------------------------------------------------- */

static void jit_int_spill_all(JitBuf *b, const JitLoopInfo *L) {
    for (uint32_t i = 0; i < L->numPromo; i++) {
        if (L->promoDirty[i]) {
            uint32_t xReg = (uint32_t)L->regToD[L->promoRegs[i]];
            e_scvtf_d_x(b, 0, xReg);
            e_strd(b, 0, R_REGS, (uint32_t)L->promoRegs[i] * 8u);
        }
    }
}

/* Check regX is within [-2^52, 2^52 - 1] (exact IEEE-754 double). Clobbers x9. */
static void jit_int_check_52(JitCtx *jc, JitBuf *b, uint32_t regX, uint32_t bailColdIdx) {
    e_eor64_asr63(b, 9, regX);
    e_lsr64(b, 9, 9, 52);
    uint32_t br = e_cbnz64_raw(b, 9, 0);
    jc_add_fixup(jc, 0, br, FIX_BC19, TGT_COLD, bailColdIdx);
}

/* Convert boxed JSValue in srcX to exact int64_t in dstX (rejecting non-num, -0.0, non-int, |x| >= 2^52).
 * Clobbers x9, d0, d1. Preserves all other regs (including x0 when srcX != 0 && dstX != 0). */
static void jit_int_unbox_reg(JitCtx *jc, JitBuf *b, uint32_t srcX, uint32_t dstX, uint32_t bailColdIdx) {
    e_cmp64(b, srcX, R_TAGBASE);
    uint32_t brTag = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, brTag, FIX_BC19, TGT_COLD, bailColdIdx);
    e_movz64(b, 9, 0x8000u, 3); /* -0.0 bits */
    e_cmp64(b, srcX, 9);
    uint32_t brNegZ = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailColdIdx);
    e_fmov_d_x(b, 0, srcX);
    e_fcvtzs_x_d(b, dstX, 0);
    e_scvtf_d_x(b, 1, dstX);
    e_fcmp(b, 0, 1);
    uint32_t brNonInt = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNonInt, FIX_BC19, TGT_COLD, bailColdIdx);
    jit_int_check_52(jc, b, dstX, bailColdIdx);
}

static inline void jit_int_unbox_x0(JitCtx *jc, JitBuf *b, uint32_t dstX, uint32_t bailColdIdx) {
    jit_int_unbox_reg(jc, b, 0u, dstX, bailColdIdx);
}

/* Same as jit_int_unbox_x0, but branches locally to `preFailBr` array in preheader! */
static void jit_int_unbox_preheader(JitBuf *b, uint32_t dstX, uint32_t *failBr, uint32_t *failCount) {
    e_cmp64(b, 0, R_TAGBASE);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_HS, 0);
    e_movz64(b, 9, 0x8000u, 3);
    e_cmp64(b, 0, 9);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_EQ, 0);
    e_fmov_d_x(b, 0, 0);
    e_fcvtzs_x_d(b, dstX, 0);
    e_scvtf_d_x(b, 1, dstX);
    e_fcmp(b, 0, 1);
    failBr[(*failCount)++] = e_bcond_raw(b, A64_NE, 0);
    e_eor64_asr63(b, 9, dstX);
    e_lsr64(b, 9, 9, 52);
    failBr[(*failCount)++] = e_cbnz64_raw(b, 9, 0);
}

static uint32_t jit_int_load(JitCtx *jc, JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t tmpX, uint32_t bailColdIdx) {
    if (L->regToD[r] >= 0) return (uint32_t)L->regToD[r];
    e_load_reg(b, tmpX, r);
    jit_int_unbox_reg(jc, b, tmpX, tmpX, bailColdIdx);
    return tmpX;
}

static void jit_int_store(JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t srcX) {
    if (L->regToD[r] >= 0) {
        uint32_t dstX = (uint32_t)L->regToD[r];
        if (dstX != srcX) e_mov64(b, dstX, srcX);
    } else {
        e_scvtf_d_x(b, 0, srcX);
        e_strd(b, 0, R_REGS, r * 8u);
    }
}

/* Unpack a SmallValue in w9 (SMI or BOXED_DOUBLE exact int) into x0; bail on anything else. */
static void jit_int_unpack_sv_w9_to_x0(JitCtx *jc, JitBuf *b, uint32_t bailColdIdx) {
    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 9, 9, 3);
    e_sxtw(b, 0, 9);
    uint32_t brDone = e_b_raw(b, 0);
    patch_b19_local(b, brNotSmi, b->len);
    e_cmp32_imm(b, 10, CH_STAG_BOXED_DOUBLE);
    uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotBox, FIX_BC19, TGT_COLD, bailColdIdx);
    e_and32_not7(b, 9, 9);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr64(b, 0, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    jit_int_unbox_x0(jc, b, 0, bailColdIdx);
    patch_b26_local(b, brDone, b->len);
}

/* Unpack SmallValue in w9 (SMI or BOXED_DOUBLE exact int52) into dstX in preheader; fail -> failBr. */
static void jit_int_unpack_preheader_w9(JitBuf *b, uint32_t dstX, uint32_t *failBr, uint32_t *failCount) {
    e_and32_7(b, 10, 9);
    e_cmp32_imm(b, 10, CH_STAG_SMI);
    uint32_t brNotSmi = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 9, 9, 3);
    e_sxtw(b, dstX, 9);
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

    uint32_t preFailBr[192];
    uint32_t preFailCount = 0;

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
        uint32_t dstX = L->upvals[u].hwReg;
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
    }
    for (uint32_t i = 0; i < L->numPromo; i++) {
        uint32_t dstX = (uint32_t)L->regToD[L->promoRegs[i]];
        if (L->promoLiveIn[i]) {
            e_load_reg(b, 0, L->promoRegs[i]);
            jit_int_unbox_preheader(b, dstX, preFailBr, &preFailCount);
        } else {
            e_mov64(b, dstX, R_ZR);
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

        /* Fused GET_UPVAL + LOAD_CELL */
        if (op == CH_OP_GET_UPVAL && p + 1u <= L->backPc && !isTarget[p + 1u] &&
            (canon[p + 1u] & 0xFFu) == CH_OP_LOAD_CELL && ((canon[p + 1u] >> 16) & 0xFFu) == a) {
            uint32_t dst = (canon[p + 1u] >> 8) & 0xFFu;
            if (dst == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a)) {
                int hw = jit_find_hoist_upval(L, rb, 1u);
                if (hw >= 0) {
                    jit_int_store(b, L, dst, (uint32_t)hw);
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
                p += 2u;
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
                    uint32_t bailIdx = GET_IBAIL(p);
                    int64_t immVal = (op == CH_OP_LOAD_INT) ? (int64_t)sbx : (int64_t)fm->consts[bx];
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
                if (op == CH_OP_LOAD_INT &&
                    (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL ||
                     op2 == CH_OP_BIT_AND || op2 == CH_OP_BIT_OR || op2 == CH_OP_BIT_XOR ||
                     op2 == CH_OP_SHL || op2 == CH_OP_SHR || op2 == CH_OP_USHR) &&
                    (a2 == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a))) {
                    uint32_t bailIdx = GET_IBAIL(p);
                    uint32_t xL = jit_int_load(jc, b, L, b2, 1, bailIdx);
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB) {
                        if (sbx >= 0 && sbx <= 4095) {
                            if (op2 == CH_OP_ADD) e_add64_imm(b, 0, xL, (uint32_t)sbx);
                            else e_sub64_imm(b, 0, xL, (uint32_t)sbx);
                        } else {
                            e_imm64(b, 9, (uint64_t)(int64_t)sbx);
                            if (op2 == CH_OP_ADD) e_add64_reg(b, 0, xL, 9);
                            else e_sub64_reg(b, 0, xL, 9);
                        }
                        jit_int_check_52(jc, b, 0, bailIdx);
                        jit_int_store(b, L, a2, 0);
                    } else if (op2 == CH_OP_MUL) {
                        e_imm64(b, 10, (uint64_t)(int64_t)sbx);
                        e_smulh(b, 9, xL, 10);
                        e_mul64(b, 0, xL, 10);
                        e_asr64(b, 10, 0, 63);
                        e_cmp64(b, 9, 10);
                        uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                        jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                        jit_int_check_52(jc, b, 0, bailIdx);
                        if (sbx <= 0) {
                            uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                            if (sbx < 0) {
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
                    } else {
                        uint32_t uimm = (uint32_t)(int32_t)sbx;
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
                        } else {
                            e_imm32(b, 9, uimm);
                            if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 0, xL, 9);
                            else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 0, xL, 9);
                            else e_eor32_reg(b, 0, xL, 9);
                            e_sxtw(b, 0, 0);
                        }
                        jit_int_store(b, L, a2, 0);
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
                break;
            case CH_OP_LOAD_CONST: {
                int64_t iv = (int64_t)fm->consts[bx];
                e_imm64(b, 0, (uint64_t)iv);
                jit_int_store(b, L, a, 0);
                break;
            }
            case CH_OP_MOVE:
                if (a != rb) {
                    uint32_t xS = jit_int_load(jc, b, L, rb, 0, bailIdx);
                    jit_int_store(b, L, a, xS);
                }
                break;
            case CH_OP_ADD: case CH_OP_SUB: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                if (op == CH_OP_ADD) e_add64_reg(b, 0, xL, xR);
                else e_sub64_reg(b, 0, xL, xR);
                jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
                break;
            }
            case CH_OP_MUL: {
                uint32_t xL = jit_int_load(jc, b, L, rb, 0, bailIdx);
                uint32_t xR = jit_int_load(jc, b, L, rc, 1, bailIdx);
                e_smulh(b, 9, xL, xR);
                e_mul64(b, 0, xL, xR);
                e_asr64(b, 10, 0, 63);
                e_cmp64(b, 9, 10);
                uint32_t brOv = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brOv, FIX_BC19, TGT_COLD, bailIdx);
                jit_int_check_52(jc, b, 0, bailIdx);
                /* Exact IEEE-754 -0.0 guard: if result == 0 and (xL | xR) < 0 -> bail */
                uint32_t brNz = e_cbnz64_raw(b, 0, 0);
                e_orr64_reg(b, 9, xL, xR);
                e_cmp64(b, 9, R_ZR);
                uint32_t brNegZ = e_bcond_raw(b, A64_LT, 0);
                jc_add_fixup(jc, 0, brNegZ, FIX_BC19, TGT_COLD, bailIdx);
                patch_b19_local(b, brNz, b->len);
                jit_int_store(b, L, a, 0);
                break;
            }
            case CH_OP_NEG: {
                uint32_t xS = jit_int_load(jc, b, L, rb, 1, bailIdx);
                uint32_t brZero = e_cbz64_raw(b, xS, 0);
                jc_add_fixup(jc, 0, brZero, FIX_BC19, TGT_COLD, bailIdx); /* -0 -> -0.0 */
                e_sub64_reg(b, 0, R_ZR, xS);
                jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
                break;
            }
            case CH_OP_INC_REG:
            case CH_OP_DEC_REG: {
                uint32_t xS = jit_int_load(jc, b, L, a, 1, bailIdx);
                if (op == CH_OP_INC_REG) e_add64_imm(b, 0, xS, 1);
                else e_sub64_imm(b, 0, xS, 1);
                jit_int_check_52(jc, b, 0, bailIdx);
                jit_int_store(b, L, a, 0);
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
                break;
            }
            case CH_OP_BIT_NOT: {
                uint32_t xS = jit_int_load(jc, b, L, rb, 0, bailIdx);
                e_mvn32(b, 0, xS);
                e_sxtw(b, 0, 0);
                jit_int_store(b, L, a, 0);
                break;
            }
            case CH_OP_GET_LENGTH: {
                int8_t ai = L->regToArr[rb];
                if (ai >= 0) {
                    uint32_t rLen = (ai == 0) ? 14u : 15u;
                    e_mov32(b, 0, rLen);
                    jit_int_store(b, L, a, 0);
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
                uint32_t rPtr = (ai == 0) ? R_ARR0 : R_ARR1;
                uint32_t rLen = (ai == 0) ? 14u : 15u;
                uint32_t rKind = (ai == 0) ? 16u : 17u;
                uint32_t xKey = jit_int_load(jc, b, L, rc, 1, bailIdx);
                /* Single unsigned compare handles both < 0 and >= len! */
                e_cmp64(b, xKey, rLen);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);

                /* PACKED_SV (4) first? Check UINT8 (1) / PACKED_SV (4) / PACKED_DOUBLE (0) / INT32 (2) */
                e_cmp32_imm(b, rKind, JIT_AKIND_PACKED_SV);
                uint32_t brNotSv = e_bcond_raw(b, A64_NE, 0);
                e_ldr32_idx(b, 9, rPtr, xKey);
                jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                uint32_t brDone0 = e_b_raw(b, 0);

                patch_b19_local(b, brNotSv, b->len);
                e_cmp32_imm(b, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(b, A64_NE, 0);
                e_ldr8_idx(b, 0, rPtr, xKey);
                uint32_t brDone1 = e_b_raw(b, 0);

                patch_b19_local(b, brNotU8, b->len);
                e_cmp32_imm(b, rKind, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(b, A64_NE, 0);
                e_ldrsw_idx(b, 0, rPtr, xKey);
                uint32_t brDone2 = e_b_raw(b, 0);

                /* PACKED_DOUBLE (0): load double, verify exact int in [-2^52, 2^52) */
                patch_b19_local(b, brNotI32, b->len);
                e_ldr64_idx(b, 0, rPtr, xKey);
                jit_int_unbox_x0(jc, b, 0, bailIdx);

                uint32_t doneGe = b->len;
                patch_b26_local(b, brDone0, doneGe);
                patch_b26_local(b, brDone1, doneGe);
                patch_b26_local(b, brDone2, doneGe);
                jit_int_store(b, L, a, 0);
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
                e_cmp64(b, xKey, rLen);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);

                /* PACKED_SV (4): check non-hole + 29-bit signed SMI -> store! */
                e_cmp32_imm(b, rKind, JIT_AKIND_PACKED_SV);
                uint32_t brNotSv = e_bcond_raw(b, A64_NE, 0);
                e_ldr32_idx(b, 9, rPtr, xKey);
                e_cmp32_imm(b, 9, CH_SV_EMPTY);
                uint32_t brHole = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(jc, 0, brHole, FIX_BC19, TGT_COLD, bailIdx);
                e_lsl64_35(b, 9, xVal);
                e_asr64(b, 9, 9, 35);
                e_cmp64(b, 9, xVal);
                uint32_t brRng = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brRng, FIX_BC19, TGT_COLD, bailIdx);
                e_lsl32(b, 9, xVal, 3);
                e_orr32_3(b, 9, 9);
                e_str32_idx(b, 9, rPtr, xKey);
                uint32_t brDone0 = e_b_raw(b, 0);

                /* PACKED_DOUBLE (0): exact int64 -> double -> strd! */
                patch_b19_local(b, brNotSv, b->len);
                uint32_t brNotPd = e_cbnz32_raw(b, rKind, 0);
                e_scvtf_d_x(b, 0, xVal);
                e_strd_idx(b, 0, rPtr, xKey);
                uint32_t brDone1 = e_b_raw(b, 0);

                patch_b19_local(b, brNotPd, b->len);
                e_cmp32_imm(b, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(b, A64_NE, 0);
                e_str8_idx(b, xVal, rPtr, xKey);
                uint32_t brDone2 = e_b_raw(b, 0);

                /* INT32 (2) */
                patch_b19_local(b, brNotU8, b->len);
                e_str32_idx(b, xVal, rPtr, xKey);

                uint32_t doneSe = b->len;
                patch_b26_local(b, brDone0, doneSe);
                patch_b26_local(b, brDone1, doneSe);
                patch_b26_local(b, brDone2, doneSe);
                break;
            }
            case CH_OP_GET_UPVAL: {
                int hw = jit_find_hoist_upval(L, rb, 0u);
                if (hw >= 0) {
                    jit_int_store(b, L, a, (uint32_t)hw);
                } else {
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    jit_int_unpack_sv_w9_to_x0(jc, b, bailIdx);
                    jit_int_store(b, L, a, 0);
                }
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
        p += jit_insn_words(op);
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
}

/* -------------------------------------------------------------------------
 * Tier B: Guarded Inner Double Loop Emitter (21 caller-saved FP regs + 4 GP-held Arrays)
 *
 * Inside the promoted loop body (ZERO C calls, ZERO callee-saved FP spills!):
 *   arr0: x24 = ptr, w14 = len, w12 = kind (, d30 = (double)len if usesGetLength)
 *   arr1: x21 = ptr, w15 = len, w13 = kind (, d31 = (double)len if usesGetLength)
 *   arr2:  x4 = ptr,  w5 = len,  w6 = kind
 *   arr3:  x7 = ptr,  w8 = len, w16 = kind
 *   d3..d7, d16..d31 = up to 20 promoted doubles + up to 4 hoisted upvals
 *   Scratches ONLY: x0, x1, x2, x3, x9, x10, x11, d0, d1, d2!
 * ------------------------------------------------------------------------- */

static void jit_loop_spill_all(JitBuf *b, const JitLoopInfo *L) {
    for (uint32_t i = 0; i < L->numPromo; i++) {
        if (L->promoDirty[i]) {
            uint32_t dReg = (uint32_t)L->regToD[L->promoRegs[i]];
            e_strd(b, dReg, R_REGS, (uint32_t)L->promoRegs[i] * 8u);
        }
    }
}

static uint32_t jit_loop_load_d(JitCtx *jc, JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t tmpD, uint32_t bailColdIdx) {
    if (L->regToD[r] >= 0) return (uint32_t)L->regToD[r];
    e_load_reg(b, 0, r);
    e_cmp64(b, 0, R_TAGBASE);
    uint32_t br = e_bcond_raw(b, A64_HS, 0);
    jc_add_fixup(jc, 0, br, FIX_BC19, TGT_COLD, bailColdIdx);
    e_fmov_d_x(b, tmpD, 0);
    return tmpD;
}

static void jit_loop_store_d(JitBuf *b, const JitLoopInfo *L, uint32_t r, uint32_t srcD) {
    if (L->regToD[r] >= 0) {
        uint32_t dstD = (uint32_t)L->regToD[r];
        if (dstD != srcD) e_fmov_d_d(b, dstD, srcD);
    } else {
        e_strd(b, srcD, R_REGS, r * 8u);
    }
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

static void jit_emit_promoted_loop(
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

    uint32_t preFailBr[192];
    uint32_t preFailCount = 0;

    /* Preheader: check !vm->hasFuelLimit ONCE */
    e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    preFailBr[preFailCount++] = e_cbnz32_raw(b, 9, 0);

    for (uint32_t i = 0; i < L->numPromo; i++) {
        uint32_t dReg = (uint32_t)L->regToD[L->promoRegs[i]];
        if (L->promoLiveIn[i]) {
            e_load_reg(b, 0, L->promoRegs[i]);
            e_cmp64(b, 0, R_TAGBASE);
            preFailBr[preFailCount++] = e_bcond_raw(b, A64_HS, 0);
            e_fmov_d_x(b, dReg, 0);
        } else {
            e_fmov_d_x(b, dReg, R_ZR);
        }
    }
    /* Guard all up-to-4 arrays directly into GP regs (ZERO stack spills!) */
    if (L->numArrs >= 1u) {
        jit_loop_guard_arr(b, L->arrRegs[0], L->arrWritten[0], R_ARR0, 14, 12,
                           L->usesGetLength ? 30u : 0xFFu, preFailBr, &preFailCount);
    }
    if (L->numArrs >= 2u) {
        jit_loop_guard_arr(b, L->arrRegs[1], L->arrWritten[1], R_ARR1, 15, 13,
                           L->usesGetLength ? 31u : 0xFFu, preFailBr, &preFailCount);
    }
    if (L->numArrs >= 3u) {
        jit_loop_guard_arr(b, L->arrRegs[2], L->arrWritten[2], 4, 5, 6, 0xFFu, preFailBr, &preFailCount);
    }
    if (L->numArrs >= 4u) {
        jit_loop_guard_arr(b, L->arrRegs[3], L->arrWritten[3], 7, 8, 16, 0xFFu, preFailBr, &preFailCount);
    }
    /* Hoist invariant upvals (width, height, rowSize, etc.) into preheader FP regs! */
    for (uint32_t u = 0; u < L->numUpvals; u++) {
        uint32_t dstD = L->upvals[u].hwReg;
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
        jit_dbl_unpack_preheader_w9(b, dstD, preFailBr, &preFailCount);
    }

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

        /* Fused GET_UPVAL + LOAD_CELL (NavierStokes width / rowSize / iterations!) */
        if (op == CH_OP_GET_UPVAL && p + 1u <= L->backPc && !isTarget[p + 1u] &&
            (canon[p + 1u] & 0xFFu) == CH_OP_LOAD_CELL && ((canon[p + 1u] >> 16) & 0xFFu) == a) {
            uint32_t dst = (canon[p + 1u] >> 8) & 0xFFu;
            if (dst == a || jit_reg_is_dead_at(canon, jc->codeLen, jc->hasTry, p + 2u, a)) {
                int hw = jit_find_hoist_upval(L, rb, 1u);
                if (hw >= 0) {
                    jit_loop_store_d(b, L, dst, (uint32_t)hw);
                } else {
                    uint32_t bailIdx = GET_BAIL(p);
                    uint32_t dstD = (L->regToD[dst] >= 0) ? (uint32_t)L->regToD[dst] : 0u;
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
                    jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                    jit_loop_store_d(b, L, dst, dstD);
                }
                p += 2u;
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
                        (void)fm;
                        e_ldrd(b, 1, R_CONSTS, bx * 8u);
                        e_fcmp(b, dL, 1);
                    }
                    uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op2) : jit_fcmp_true_cond(op2);
                    if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                        EMIT_EXIT_BRANCH(cond, tgtPc);
                    } else if (specBrCount < 256u) {
                        specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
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
                    uint32_t dL = jit_loop_load_d(jc, b, L, b2, 0, bailIdx);
                    uint32_t dstD = (L->regToD[a2] >= 0) ? (uint32_t)L->regToD[a2] : 0u;
                    if (op2 == CH_OP_ADD || op2 == CH_OP_SUB || op2 == CH_OP_MUL) {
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
                    } else {
                        e_fjcvtzs(b, 9, dL);
                        uint32_t uimm = (uint32_t)(int32_t)sbx;
                        if (op2 == CH_OP_SHL) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_lsl32(b, 9, 9, sh);
                            e_scvtf_d_w(b, dstD, 9);
                        } else if (op2 == CH_OP_SHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_asr32(b, 9, 9, sh);
                            e_scvtf_d_w(b, dstD, 9);
                        } else if (op2 == CH_OP_USHR) {
                            uint32_t sh = uimm & 31u;
                            if (sh) e_lsr32(b, 9, 9, sh);
                            e_ucvtf_d_w(b, dstD, 9);
                        } else {
                            if (op2 == CH_OP_BIT_OR && uimm == 0u) {
                                /* `x | 0` -> just fjcvtzs + scvtf! */
                            } else {
                                e_imm32(b, 10, uimm);
                                if (op2 == CH_OP_BIT_AND) e_and32_reg(b, 9, 9, 10);
                                else if (op2 == CH_OP_BIT_OR) e_orr32_reg(b, 9, 9, 10);
                                else e_eor32_reg(b, 9, 9, 10);
                            }
                            e_scvtf_d_w(b, dstD, 9);
                        }
                    }
                    jit_loop_store_d(b, L, a2, dstD);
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
            uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
            uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
            e_fcmp(b, dL, dR);
            uint32_t cond = (jmpOp == CH_OP_JMP_FALSE) ? jit_fcmp_false_cond(op) : jit_fcmp_true_cond(op);
            if (tgtPc < L->hdrPc || tgtPc > L->backPc) {
                EMIT_EXIT_BRANCH(cond, tgtPc);
            } else if (specBrCount < 256u) {
                specBrs[specBrCount++] = (SpecBr){ e_bcond_raw(b, cond, 0), tgtPc, FIX_BC19 };
            }
            p += 2u;
            continue;
        }

        uint32_t bailIdx = GET_BAIL(p);
        switch (op) {
            case CH_OP_NOP: break;
            case CH_OP_LOAD_INT: {
                double immD = (double)sbx;
                uint64_t bits = 0; memcpy(&bits, &immD, 8);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                if (sbx == 0) e_fmov_d_x(b, dstD, R_ZR);
                else if (sbx == 1) e_fmov_d_1(b, dstD);
                else { e_imm64(b, 0, bits); e_fmov_d_x(b, dstD, 0); }
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_LOAD_CONST: {
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                e_ldrd(b, dstD, R_CONSTS, bx * 8u);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_MOVE: {
                if (a != rb) {
                    uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                    jit_loop_store_d(b, L, a, dS);
                }
                break;
            }
            case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: {
                uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                if (op == CH_OP_ADD) e_fadd(b, dstD, dL, dR);
                else if (op == CH_OP_SUB) e_fsub(b, dstD, dL, dR);
                else if (op == CH_OP_MUL) e_fmul(b, dstD, dL, dR);
                else e_fdiv(b, dstD, dL, dR);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                e_fjcvtzs(b, 9, dL);
                e_fjcvtzs(b, 10, dR);
                if (op == CH_OP_BIT_AND)      { e_and32_reg(b, 9, 9, 10); e_scvtf_d_w(b, dstD, 9); }
                else if (op == CH_OP_BIT_OR)  { e_orr32_reg(b, 9, 9, 10); e_scvtf_d_w(b, dstD, 9); }
                else if (op == CH_OP_BIT_XOR) { e_eor32_reg(b, 9, 9, 10); e_scvtf_d_w(b, dstD, 9); }
                else if (op == CH_OP_SHL)     { e_lslv32(b, 9, 9, 10);    e_scvtf_d_w(b, dstD, 9); }
                else if (op == CH_OP_SHR)     { e_asrv32(b, 9, 9, 10);    e_scvtf_d_w(b, dstD, 9); }
                else                          { e_lsrv32(b, 9, 9, 10);    e_ucvtf_d_w(b, dstD, 9); }
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_NEG: {
                uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                e_fneg(b, dstD, dS);
                e_fcmp(b, dstD, dstD);
                uint32_t brOk = e_bcond_raw(b, A64_VC, 0);
                e_imm64(b, 0, CH_CANONICAL_NAN_BITS);
                e_fmov_d_x(b, dstD, 0);
                patch_b19_local(b, brOk, b->len);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_BIT_NOT: {
                uint32_t dS = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                e_fjcvtzs(b, 9, dS);
                e_mvn32(b, 9, 9);
                e_scvtf_d_w(b, dstD, 9);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_INC_REG:
            case CH_OP_DEC_REG: {
                uint32_t dS = jit_loop_load_d(jc, b, L, a, 0, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                e_fmov_d_1(b, 1);
                if (op == CH_OP_INC_REG) e_fadd(b, dstD, dS, 1);
                else e_fsub(b, dstD, dS, 1);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_GET_UPVAL: {
                int hw = jit_find_hoist_upval(L, rb, 0u);
                if (hw >= 0) {
                    jit_loop_store_d(b, L, a, (uint32_t)hw);
                } else {
                    uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                    e_ldr32(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
                    e_ldr32(b, 9, 9, (uint32_t)sizeof(ChClosureCell) + rb * 4u);
                    jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                    jit_loop_store_d(b, L, a, dstD);
                }
                break;
            }
            case CH_OP_LOAD_CELL: {
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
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
                jit_dbl_unpack_sv_w9_stream(jc, b, 0u, dstD, bailIdx);
                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_GET_LENGTH: {
                int8_t ai = L->regToArr[rb];
                if (ai == 0 || ai == 1) {
                    uint32_t dLen = (ai == 0) ? 30u : 31u;
                    jit_loop_store_d(b, L, a, dLen);
                } else if (ai == 2 || ai == 3) {
                    uint32_t rLen = (ai == 2) ? 5u : 8u;
                    uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;
                    e_ucvtf_d_w(b, dstD, rLen);
                    jit_loop_store_d(b, L, a, dstD);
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
                uint32_t rPtr, rLen, rKind;
                if (ai == 0)      { rPtr = R_ARR0; rLen = 14u; rKind = 12u; }
                else if (ai == 1) { rPtr = R_ARR1; rLen = 15u; rKind = 13u; }
                else if (ai == 2) { rPtr = 4u;     rLen = 5u;  rKind = 6u;  }
                else              { rPtr = 7u;     rLen = 8u;  rKind = 16u; }
                uint32_t dKey = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                uint32_t dstD = (L->regToD[a] >= 0) ? (uint32_t)L->regToD[a] : 0u;

                /* Single-instruction ARMv8.3 FJCVTZS key check + bounds check!
                 * Preheader guarded rLen < 2^31 so negative int32 fails unsigned cmp w11, wLen. */
                e_fjcvtzs(b, 11, dKey);
                uint32_t brKey = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brKey, FIX_BC19, TGT_COLD, bailIdx);
                e_cmp32(b, 11, rLen);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);

                /* Ultra-tight PACKED_DOUBLE inline path (2 insns!); other kinds live in coldB */
                uint32_t coldKindIdx = jc->coldB.len;
                uint32_t brNotPD = e_cbnz32_raw(b, rKind, 0);
                jc_add_fixup(jc, 0, brNotPD, FIX_BC19, TGT_COLD, coldKindIdx);
                e_ldrd_idx(b, dstD, rPtr, 11);

                /* Cold non-PACKED_DOUBLE handlers in coldB */
                JitBuf *cb = &jc->coldB;
                e_cmp32_imm(cb, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(cb, A64_NE, 0);
                e_ldr8_idx(cb, 9, rPtr, 11);
                e_ucvtf_d_w(cb, dstD, 9);
                uint32_t brDone1 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotU8, cb->len);
                e_cmp32_imm(cb, rKind, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(cb, A64_NE, 0);
                e_ldr32_idx(cb, 9, rPtr, 11);
                e_scvtf_d_w(cb, dstD, 9);
                uint32_t brDone2 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotI32, cb->len);
                e_cmp32_imm(cb, rKind, JIT_AKIND_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(cb, A64_NE, 0);
                e_ldrd_idx(cb, dstD, rPtr, 11);
                e_fcmp(cb, dstD, dstD);
                uint32_t brF64Ok = e_bcond_raw(cb, A64_VC, 0);
                e_imm64(cb, 9, CH_CANONICAL_NAN_BITS);
                e_fmov_d_x(cb, dstD, 9);
                patch_b19_local(cb, brF64Ok, cb->len);
                uint32_t brDone3 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotF64, cb->len);
                e_ldr32_idx(cb, 9, rPtr, 11);
                jit_dbl_unpack_sv_w9_stream(jc, cb, 1u, dstD, bailIdx);

                uint32_t coldDone = cb->len;
                patch_b26_local(cb, brDone1, coldDone);
                patch_b26_local(cb, brDone2, coldDone);
                patch_b26_local(cb, brDone3, coldDone);
                uint32_t brColdBack = e_b_raw(cb, 0);
                jc_add_fixup(jc, 1, brColdBack, FIX_B26, TGT_MAIN, b->len);

                jit_loop_store_d(b, L, a, dstD);
                break;
            }
            case CH_OP_SET_ELEM: {
                int8_t ai = L->regToArr[a];
                if (ai < 0) {
                    uint32_t brBail = e_b_raw(b, 0);
                    jc_add_fixup(jc, 0, brBail, FIX_B26, TGT_COLD, bailIdx);
                    break;
                }
                uint32_t rPtr, rLen, rKind;
                if (ai == 0)      { rPtr = R_ARR0; rLen = 14u; rKind = 12u; }
                else if (ai == 1) { rPtr = R_ARR1; rLen = 15u; rKind = 13u; }
                else if (ai == 2) { rPtr = 4u;     rLen = 5u;  rKind = 6u;  }
                else              { rPtr = 7u;     rLen = 8u;  rKind = 16u; }
                uint32_t dKey = jit_loop_load_d(jc, b, L, rb, 1, bailIdx);
                uint32_t dVal = jit_loop_load_d(jc, b, L, rc, 0, bailIdx);

                e_fjcvtzs(b, 11, dKey);
                uint32_t brKey = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(jc, 0, brKey, FIX_BC19, TGT_COLD, bailIdx);
                e_cmp32(b, 11, rLen);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(jc, 0, brOob, FIX_BC19, TGT_COLD, bailIdx);

                /* Ultra-tight PACKED_DOUBLE inline path (2 insns!); other kinds live in coldB */
                uint32_t coldKindIdx = jc->coldB.len;
                uint32_t brNotPD = e_cbnz32_raw(b, rKind, 0);
                jc_add_fixup(jc, 0, brNotPD, FIX_BC19, TGT_COLD, coldKindIdx);
                e_strd_idx(b, dVal, rPtr, 11);

                /* Cold non-PACKED_DOUBLE handlers in coldB (must NOT touch x4..x8, x12..x16, x21, x24!) */
                JitBuf *cb = &jc->coldB;
                e_cmp32_imm(cb, rKind, JIT_AKIND_UINT8);
                uint32_t brNotU8 = e_bcond_raw(cb, A64_NE, 0);
                e_fjcvtzs(cb, 9, dVal);
                e_str8_idx(cb, 9, rPtr, 11);
                uint32_t brDone1 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotU8, cb->len);
                e_cmp32_imm(cb, rKind, JIT_AKIND_INT32);
                uint32_t brNotI32 = e_bcond_raw(cb, A64_NE, 0);
                e_fjcvtzs(cb, 9, dVal);
                e_str32_idx(cb, 9, rPtr, 11);
                uint32_t brDone2 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotI32, cb->len);
                e_cmp32_imm(cb, rKind, JIT_AKIND_FLOAT64);
                uint32_t brNotF64 = e_bcond_raw(cb, A64_NE, 0);
                e_strd_idx(cb, dVal, rPtr, 11);
                uint32_t brDone3 = e_b_raw(cb, 0);

                patch_b19_local(cb, brNotF64, cb->len);
                e_ldr32_idx(cb, 9, rPtr, 11);
                e_cmp32_imm(cb, 9, CH_SV_EMPTY);
                uint32_t brHole = e_bcond_raw(cb, A64_EQ, 0);
                jc_add_fixup(jc, 1, brHole, FIX_BC19, TGT_COLD, bailIdx);
                e_fjcvtzs(cb, 9, dVal);
                uint32_t brNi = e_bcond_raw(cb, A64_NE, 0);
                jc_add_fixup(jc, 1, brNi, FIX_BC19, TGT_COLD, bailIdx);
                e_lsl32(cb, 10, 9, 3);
                e_asr32(cb, 2, 10, 3);
                e_cmp32(cb, 9, 2);
                uint32_t brRng = e_bcond_raw(cb, A64_NE, 0);
                jc_add_fixup(jc, 1, brRng, FIX_BC19, TGT_COLD, bailIdx);
                e_orr32_3(cb, 10, 10);
                e_str32_idx(cb, 10, rPtr, 11);

                uint32_t coldDone = cb->len;
                patch_b26_local(cb, brDone1, coldDone);
                patch_b26_local(cb, brDone2, coldDone);
                patch_b26_local(cb, brDone3, coldDone);
                uint32_t brColdBack = e_b_raw(cb, 0);
                jc_add_fixup(jc, 1, brColdBack, FIX_B26, TGT_MAIN, b->len);
                break;
            }
            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                uint32_t dL = jit_loop_load_d(jc, b, L, rb, 0, bailIdx);
                uint32_t dR = jit_loop_load_d(jc, b, L, rc, 1, bailIdx);
                e_fcmp(b, dL, dR);
                e_imm64(b, 9, CH_ETAG_TRUE);
                e_imm64(b, 10, CH_ETAG_FALSE);
                e_csel64(b, 0, 9, 10, jit_fcmp_true_cond(op));
                e_store_reg(b, 0, a);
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
        p += jit_insn_words(op);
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
    uint32_t brDone = e_cbz32_raw(b, wCnt, 0);
    uint32_t loopTop = b->len;
    e_add64_uxtw(b, wReg, R_CAGE, wReg, 0);
    e_ldr32(b, wReg, wReg, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brZero = e_cbz32_raw(b, wReg, 0);
    jc_add_fixup(jc, 0, brZero, FIX_BC19, TGT_COLD, coldIdx);
    e_sub32_imm(b, wCnt, wCnt, 1);
    e_cbnz32_raw(b, wCnt, (int32_t)loopTop - (int32_t)b->len);
    patch_b19_local(b, brDone, b->len);
}

static void jit_emit_get_prop_pic(
    JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t objReg,
    uint32_t atomId, uint32_t icIdx, const ChFuncMeta *fm, const ChVmState *vm
) {
    (void)vm;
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

    /* Guard obj is non-null CH_CELL_OBJECT */
    e_load_reg(b, 0, objReg);
    e_lsr64(b, 9, 0, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 10);
    uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotObj, FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(b, 9, 0);
    uint32_t brNullOff = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brNullOff, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = objPtr */
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 9, CH_CELL_OBJECT);
    uint32_t brNotCell = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotCell, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w11 = obj shapeId */

    /* Hybrid baked fast path: CH_PIC_OWN_INLINE shape->slot mappings are immutable (LLP 0003)
     * and do not depend on picEpoch, so bake warmed own-inline entries as direct immediates
     * ahead of the dynamic GC-safe entries[0..3] + megaGetCache fallback! */
    uint32_t bakedHits[4];
    uint32_t bakedHitCnt = 0;
    {
        const ChPic4 *pic = &fm->ics[icIdx];
        if (pic->entries[0].shapeId != CH_PIC_MEGA_SENTINEL) {
            for (uint32_t k = 0; k < 4u; k++) {
                const ChPicEntry e = pic->entries[k];
                if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
                if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                    e_cmp32_val(b, 11, e.shapeId, 9);
                    uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 0, 10, (uint32_t)sizeof(ChObjectCell) + e.slot * 4u);
                    bakedHits[bakedHitCnt++] = e_b_raw(b, 0);
                    patch_b19_local(b, brMiss, b->len);
                }
            }
        }
    }

    e_ldr32(b, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch)); /* w12 = picEpoch */

    /* Dynamic scan of fm->ics[icIdx].entries[0..3] (survives major GC & late polymorphism!) */
    e_imm64(b, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 13, 11);
    uint32_t brFound0 = e_bcond_raw(b, A64_EQ, 0);

    /* Check CH_PIC_MEGA_SENTINEL -> inline vm->megaGetCache own-property probe */
    e_imm32(b, 9, CH_PIC_MEGA_SENTINEL);
    e_cmp32(b, 13, 9);
    uint32_t brNotMega = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(b, 9, 9, 8);
    e_cmp32(b, 9, 12);
    uint32_t brMegaEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMegaEp, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9); /* CH_FLAG_ARGUMENTS */
    uint32_t brMegaArgs = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMegaArgs, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(b, 16, R_VM, (uint32_t)offsetof(ChVmState, megaGetCache));
    uint32_t brNoMega = e_cbz64_raw(b, 16, 0);
    jc_add_fixup(jc, 0, brNoMega, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot)); /* w15 = globalAtom */
    e_imm32(b, 9, 2654435761u);
    e_mul32(b, 9, 11, 9);
    e_imm32(b, 13, 2246822519u);
    e_mul32(b, 13, 15, 13);
    e_eor32_reg(b, 9, 9, 13);
    e_lsr32(b, 9, 9, 21); /* 0..2047 */
    e_add64_lsl1(b, 9, 9, 9); /* *3 */
    e_lsl64_3(b, 9, 9);       /* *24 */
    e_add64_reg(b, 14, 16, 9); /* x14 = me */
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, shapeId));
    e_cmp32(b, 9, 11);
    uint32_t brMSh = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMSh, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, atomId));
    e_cmp32(b, 9, 15);
    uint32_t brMAt = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMAt, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChMegaGetEntry, kindEpoch));
    e_lsr32(b, 9, 13, 8);
    e_cmp32(b, 9, 12);
    uint32_t brMEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 13, 13);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_cmp32_imm(b, 13, CH_PIC_OWN_INLINE);
    uint32_t brMNotOwn = e_bcond_raw(b, A64_NE, 0);
    e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brMegaHitOwn = e_b_raw(b, 0);
    patch_b19_local(b, brMNotOwn, b->len);
    e_cmp32_imm(b, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brMNotOvf = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMNotOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brMNoOvf = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brMNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brMegaHitOvf = e_b_raw(b, 0);

    /* Scan entries[1..3] */
    patch_b19_local(b, brNotMega, b->len);
    e_add64_imm(b, 15, 14, 64); /* &entries[4] */
    uint32_t scanLoop = b->len;
    e_add64_imm(b, 14, 14, 16);
    e_cmp64(b, 14, 15);
    uint32_t brScanEnd = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brScanEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 13, 11);
    uint32_t brFoundN = e_bcond_raw(b, A64_EQ, 0);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(b, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(b, (int32_t)scanLoop - (int32_t)b->len);

    /* Found matching entry at x14 */
    uint32_t foundBlk = b->len;
    patch_b19_local(b, brFound0, foundBlk);
    patch_b19_local(b, brFoundN, foundBlk);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(b, 9, 13, 8);
    e_cmp32(b, 9, 12);
    uint32_t brBadEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 13, 13);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    /* CH_PIC_OWN_INLINE (1) */
    e_cmp32_imm(b, 13, CH_PIC_OWN_INLINE);
    uint32_t brNotOwn = e_bcond_raw(b, A64_NE, 0);
    e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitOwn = e_b_raw(b, 0);

    /* CH_PIC_OWN_OVERFLOW (2) */
    patch_b19_local(b, brNotOwn, b->len);
    e_cmp32_imm(b, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brNotOvf = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brNoOvf = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitOvf = e_b_raw(b, 0);

    /* CH_PIC_PROTO_INLINE (3) */
    patch_b19_local(b, brNotOvf, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_INLINE);
    uint32_t brNotPI = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPIZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPIZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPIM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPIM, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPI = e_b_raw(b, 0);

    /* CH_PIC_PROTO_DEEP_INLINE (22) */
    patch_b19_local(b, brNotPI, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brNotPD = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPDZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPDZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPDM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPDM, FIX_BC19, TGT_COLD, coldIdx);
    e_lsr32(b, 16, 15, 16); /* hops */
    e_walk_proto_hops(jc, b, 9, 16, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPD = e_b_raw(b, 0);

    /* CH_PIC_PROTO_OVERFLOW (23) */
    patch_b19_local(b, brNotPD, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brNotPO = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPOZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPOZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPOM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPOM, FIX_BC19, TGT_COLD, coldIdx);
    e_lsr32(b, 16, 15, 16); /* hops */
    e_walk_proto_hops(jc, b, 9, 16, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr32(b, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brPONoOvf = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPO = e_b_raw(b, 0);

    /* CH_PIC_PROTO_ABSENT (17) */
    patch_b19_local(b, brNotPO, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_ABSENT);
    uint32_t brNotAbs = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotAbs, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brAbsZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brAbsZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brAbsM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brAbsM, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr8(b, 16, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 16, CH_CELL_OBJECT);
    uint32_t brAbsK = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brAbsK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(b, 16, 15);
    uint32_t brAbsS = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brAbsS, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 9, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brAbsP = e_cbnz32_raw(b, 16, 0);
    jc_add_fixup(jc, 0, brAbsP, FIX_BC19, TGT_COLD, coldIdx);
    e_store_reg(b, R_UNDEF, dst);
    uint32_t brDoneAbs = e_b_raw(b, 0);

    /* Unpack SV and store */
    uint32_t unpackBlk = b->len;
    for (uint32_t k = 0; k < bakedHitCnt; k++) patch_b26_local(b, bakedHits[k], unpackBlk);
    patch_b26_local(b, brMegaHitOwn, unpackBlk);
    patch_b26_local(b, brMegaHitOvf, unpackBlk);
    patch_b26_local(b, brHitOwn, unpackBlk);
    patch_b26_local(b, brHitOvf, unpackBlk);
    patch_b26_local(b, brHitPI, unpackBlk);
    patch_b26_local(b, brHitPD, unpackBlk);
    patch_b26_local(b, brHitPO, unpackBlk);
    e_unpack_sv_inline(jc, b);
    e_store_reg(b, 0, dst);

    patch_b26_local(b, brDoneAbs, b->len);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
}

static void jit_emit_set_prop_pic(
    JitCtx *jc, JitBuf *b, uint32_t objReg, uint32_t valReg,
    uint32_t rawAtom, uint32_t icIdx, const ChFuncMeta *fm, const ChVmState *vm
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

    e_ldr32(b, 13, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w13 = shapeId */

    /* Hybrid baked fast path for immutable CH_PIC_OWN_INLINE entries (0 IC memory loads!) */
    uint32_t bakedOwnBrs[4];
    uint32_t bakedOwnCnt = 0;
    {
        const ChPic4 *pic = &fm->ics[icIdx];
        for (uint32_t k = 0; k < 4u; k++) {
            const ChPicEntry e = pic->entries[k];
            if (e.shapeId == 0u || e.shapeId == CH_PIC_MEGA_SENTINEL) break;
            if ((e.kindEpoch & 0xFFu) == CH_PIC_OWN_INLINE && e.slot < 256u) {
                e_cmp32_val(b, 13, e.shapeId, 9);
                uint32_t brMiss = e_bcond_raw(b, A64_NE, 0);
                e_imm32(b, 15, e.slot);
                bakedOwnBrs[bakedOwnCnt++] = e_b_raw(b, 0);
                patch_b19_local(b, brMiss, b->len);
            }
        }
    }

    e_ldr32(b, 15, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));

    /* Dynamic scan of entries[0..3] */
    e_imm64(b, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 9, 13);
    uint32_t brFound0 = e_bcond_raw(b, A64_EQ, 0);
    e_add64_imm(b, 16, 14, 64);
    uint32_t scanLoop = b->len;
    e_add64_imm(b, 14, 14, 16);
    e_cmp64(b, 14, 16);
    uint32_t brEnd = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 9, 13);
    uint32_t brFoundN = e_bcond_raw(b, A64_EQ, 0);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(b, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(b, (int32_t)scanLoop - (int32_t)b->len);

    uint32_t foundBlk = b->len;
    patch_b19_local(b, brFound0, foundBlk);
    patch_b19_local(b, brFoundN, foundBlk);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(b, 9, 13);
    /* CH_PIC_OWN_INLINE (1) does not depend on picEpoch */
    e_cmp32_imm(b, 9, CH_PIC_OWN_INLINE);
    uint32_t brNotOwnDyn = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    /* Shared CH_PIC_OWN_INLINE store block: x10 = objPtr, w12 = flags, w15 = slot, x1 = val */
    uint32_t ownStoreBlk = b->len;
    for (uint32_t k = 0; k < bakedOwnCnt; k++) patch_b26_local(b, bakedOwnBrs[k], ownStoreBlk);
    /* Fast in-place update when overwriting a CH_FLAG_BOXED_OWNED double slot with a number! */
    e_cmp64(b, 1, R_TAGBASE);
    uint32_t brNotNumOwn = e_bcond_raw(b, A64_HS, 0);
    e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 9, 9, 15); /* oldSv */
    e_and32_7(b, 11, 9);
    e_cmp32_imm(b, 11, CH_STAG_BOXED_DOUBLE);
    uint32_t brNotOldBox = e_bcond_raw(b, A64_NE, 0);
    e_and32_not7(b, 9, 9);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr8(b, 11, 9, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 11); /* CH_FLAG_BOXED_OWNED */
    uint32_t brNotOwned = e_bcond_raw(b, A64_EQ, 0);
    e_str64(b, 1, 9, (uint32_t)offsetof(ChBoxedDoubleCell, value));
    uint32_t brDoneInPlace = e_b_raw(b, 0);

    uint32_t packOwnBlk = b->len;
    patch_b19_local(b, brNotNumOwn, packOwnBlk);
    patch_b19_local(b, brNotOldBox, packOwnBlk);
    patch_b19_local(b, brNotOwned, packOwnBlk);
    e_pack_sv_inline(jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
    e_emit_wb_guard(jc, b, 12, coldIdx);
    e_add64_imm(b, 10, 10, (uint32_t)sizeof(ChObjectCell));
    e_str32_idx(b, 2, 10, 15);
    uint32_t brDoneOwn = e_b_raw(b, 0);

    patch_b19_local(b, brNotOwnDyn, b->len);
    e_lsr32(b, 9, 13, 8);
    e_cmp32(b, 9, 15);
    uint32_t brBadEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 13, 13);

    /* CH_PIC_OWN_OVERFLOW (2) */
    e_cmp32_imm(b, 13, CH_PIC_OWN_OVERFLOW);
    uint32_t brNotOvf = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 16, 10, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brNoOvf = e_cbz32_raw(b, 16, 0);
    jc_add_fixup(jc, 0, brNoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 16, R_CAGE, 16, 0);
    e_ldr8(b, 12, 16, (uint32_t)offsetof(ChCellHeader, flags)); /* overflow cell flags */
    e_pack_sv_inline(jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 12);
    e_emit_wb_guard(jc, b, 12, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_add64_imm(b, 16, 16, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_str32_idx(b, 2, 16, 9);
    uint32_t brDoneOvf = e_b_raw(b, 0);

    /* CH_PIC_ADD_INLINE (4) & CH_PIC_ADD_INLINE_PROTO (19) */
    patch_b19_local(b, brNotOvf, b->len);
    /* Must be nursery, extensible, and not a proto holder! */
    e_tst32_0x08(b, 12); /* CH_FLAG_OLD_GEN */
    uint32_t brOld = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brOld, FIX_BC19, TGT_COLD, coldIdx);
    e_tst32_0x10(b, 12); /* CH_FLAG_NON_EXTENSIBLE */
    uint32_t brNonExt = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNonExt, FIX_BC19, TGT_COLD, coldIdx);
    e_tst32_0x01(b, 12); /* CH_FLAG_PROTO_HOLDER */
    uint32_t brPH = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPH, FIX_BC19, TGT_COLD, coldIdx);

    e_cmp32_imm(b, 13, CH_PIC_ADD_INLINE_PROTO);
    uint32_t brNotAddP = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    e_ldr32(b, 11, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 11);
    uint32_t brPr = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPr, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_and32_ff(b, 15, 9);    /* w15 = addSlot */
    e_lsr32(b, 16, 9, 8);    /* w16 = newShape */
    uint32_t brDoAdd = e_b_raw(b, 0);

    patch_b19_local(b, brNotAddP, b->len);
    e_cmp32_imm(b, 13, CH_PIC_ADD_INLINE);
    uint32_t brNotAdd = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotAdd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));

    patch_b26_local(b, brDoAdd, b->len);
    e_ldr16(b, 9, 10, (uint32_t)offsetof(ChCellHeader, aux)); /* inlineCap */
    e_cmp32(b, 9, 15);
    uint32_t brCap = e_bcond_raw(b, A64_LS, 0);
    jc_add_fixup(jc, 0, brCap, FIX_BC19, TGT_COLD, coldIdx);
    /* Container is verified nursery -> zero WB needed, inline box double allowed! */
    e_pack_sv_inline(jc, b, coldIdx, 1, (uint8_t)CH_FLAG_BOXED_OWNED, 0xFFu);
    e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_str32_idx(b, 2, 9, 15);
    e_str32(b, 16, 10, (uint32_t)offsetof(ChCellHeader, extra));

    uint32_t doneSp = b->len;
    patch_b26_local(b, brDoneInPlace, doneSp);
    patch_b26_local(b, brDoneOwn, doneSp);
    patch_b26_local(b, brDoneOvf, doneSp);
    jc_add_fixup(jc, 1, brBack, FIX_B26, TGT_MAIN, doneSp);
}

static void jit_emit_call_method_pic(
    JitCtx *jc, JitBuf *b, uint32_t dst, uint32_t recvReg, uint32_t argc,
    uint32_t atomId, uint32_t icIdx, const ChFuncMeta *fm, const ChVmState *vm
) {
    (void)vm;
    uint32_t coldIdx = jc->coldB.len;
    e_sub64_imm(&jc->coldB, R_SP, R_SP, 16);
    e_add64_imm(&jc->coldB, 9, R_SP, jc->scratch0Off + 16u);
    e_str64(&jc->coldB, 9, R_SP, 0);
    e_mov64(&jc->coldB, 0, R_VM);
    e_mov64(&jc->coldB, 1, R_FP);
    e_imm32(&jc->coldB, 2, jc->numRegs);
    e_load_reg(&jc->coldB, 3, recvReg);
    e_imm32(&jc->coldB, 4, atomId);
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

    /* x1 = thisVal (preserved all the way into e_emit_direct_call!) */
    e_load_reg(b, 1, recvReg);
    e_lsr64(b, 9, 1, 48);
    e_cmp32_val(b, 9, 0xFFFEu, 10);
    uint32_t br1 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, br1, FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(b, 9, 1);
    uint32_t brNull = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brNull, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 10, R_CAGE, 9, 0); /* x10 = objPtr */
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 9, CH_CELL_OBJECT);
    uint32_t br2 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, br2, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 11, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w11 = shapeId */
    e_ldr32(b, 12, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));

    e_imm64(b, 14, (uint64_t)(uintptr_t)&fm->ics[icIdx]);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 13, 11);
    uint32_t brFound0 = e_bcond_raw(b, A64_EQ, 0);

    /* Megamorphic method lookup -> inline vm->megaGetCache[CH_MEGA_GET_INDEX(sh ^ objProto, globalAtom)]! */
    e_imm32(b, 9, CH_PIC_MEGA_SENTINEL);
    e_cmp32(b, 13, 9);
    uint32_t brNotMega = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(b, 9, 9, 8);
    e_cmp32(b, 9, 12);
    uint32_t brMEp0 = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMEp0, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x40(b, 9); /* CH_FLAG_ARGUMENTS */
    uint32_t brMArg = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMArg, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 10, (uint32_t)offsetof(ChObjectCell, proto)); /* w16 = objProto */
    uint32_t brMNoPr = e_cbz32_raw(b, 16, 0);
    jc_add_fixup(jc, 0, brMNoPr, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr64(b, 0, R_VM, (uint32_t)offsetof(ChVmState, megaGetCache));
    uint32_t brMNoTab = e_cbz64_raw(b, 0, 0);
    jc_add_fixup(jc, 0, brMNoTab, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot)); /* w15 = globalAtom */
    e_eor32_reg(b, 9, 11, 16); /* sh ^ objProto */
    e_imm32(b, 13, 2654435761u);
    e_mul32(b, 9, 9, 13);
    e_imm32(b, 13, 2246822519u);
    e_mul32(b, 13, 15, 13);
    e_eor32_reg(b, 9, 9, 13);
    e_lsr32(b, 9, 9, 21);
    e_add64_lsl1(b, 9, 9, 9);
    e_lsl64_3(b, 9, 9);
    e_add64_reg(b, 14, 0, 9); /* x14 = me */
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, shapeId));
    e_cmp32(b, 9, 11);
    uint32_t brMSh = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMSh, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, atomId));
    e_cmp32(b, 9, 15);
    uint32_t brMAt = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMAt, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChMegaGetEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brMAux = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMAux, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChMegaGetEntry, kindEpoch));
    e_lsr32(b, 9, 13, 8);
    e_cmp32(b, 9, 12);
    uint32_t brMEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 13, 13);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChMegaGetEntry, slot));
    e_ldr32(b, 17, 14, (uint32_t)offsetof(ChMegaGetEntry, holderShape));

    /* Mega CH_PIC_PROTO_INLINE */
    e_cmp32_imm(b, 13, CH_PIC_PROTO_INLINE);
    uint32_t brMNotPI = e_bcond_raw(b, A64_NE, 0);
    e_add64_uxtw(b, 9, R_CAGE, 16, 0);
    e_ldr8(b, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 0, CH_CELL_OBJECT);
    uint32_t brMPK = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(b, 0, 17);
    uint32_t brMPS = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPS, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brMHitPI = e_b_raw(b, 0);

    /* Mega CH_PIC_PROTO_DEEP_INLINE */
    patch_b19_local(b, brMNotPI, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brMNotPD = e_bcond_raw(b, A64_NE, 0);
    e_mov32(b, 9, 16);
    e_lsr32(b, 0, 15, 16);
    e_walk_proto_hops(jc, b, 9, 0, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr8(b, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 0, CH_CELL_OBJECT);
    uint32_t brMPDK = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPDK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(b, 0, 17);
    uint32_t brMPDS = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPDS, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brMHitPD = e_b_raw(b, 0);

    /* Mega CH_PIC_PROTO_OVERFLOW */
    patch_b19_local(b, brMNotPD, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brMNotPO = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMNotPO, FIX_BC19, TGT_COLD, coldIdx);
    e_mov32(b, 9, 16);
    e_lsr32(b, 0, 15, 16);
    e_walk_proto_hops(jc, b, 9, 0, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr8(b, 0, 9, (uint32_t)offsetof(ChCellHeader, kind));
    e_cmp32_imm(b, 0, CH_CELL_OBJECT);
    uint32_t brMPOK = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPOK, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 0, 9, (uint32_t)offsetof(ChCellHeader, extra));
    e_cmp32(b, 0, 17);
    uint32_t brMPOS = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brMPOS, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brMPONoOvf = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brMPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brMHitPO = e_b_raw(b, 0);

    /* Scan entries[1..3] */
    patch_b19_local(b, brNotMega, b->len);
    e_add64_imm(b, 15, 14, 64);
    uint32_t scanLoop = b->len;
    e_add64_imm(b, 14, 14, 16);
    e_cmp64(b, 14, 15);
    uint32_t brScanEnd = e_bcond_raw(b, A64_EQ, 0);
    jc_add_fixup(jc, 0, brScanEnd, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, shapeId));
    e_cmp32(b, 13, 11);
    uint32_t brFoundN = e_bcond_raw(b, A64_EQ, 0);
    e_ldr32(b, 9, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_and32_ff(b, 9, 9);
    uint32_t brEmpty = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brEmpty, FIX_BC19, TGT_COLD, coldIdx);
    e_b_raw(b, (int32_t)scanLoop - (int32_t)b->len);

    uint32_t foundBlk = b->len;
    patch_b19_local(b, brFound0, foundBlk);
    patch_b19_local(b, brFoundN, foundBlk);
    e_ldr32(b, 13, 14, (uint32_t)offsetof(ChPicEntry, kindEpoch));
    e_lsr32(b, 9, 13, 8);
    e_cmp32(b, 9, 12);
    uint32_t brBadEp = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brBadEp, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ff(b, 13, 13);
    e_ldr32(b, 15, 14, (uint32_t)offsetof(ChPicEntry, slot));

    /* CH_PIC_PROTO_INLINE (3) */
    e_cmp32_imm(b, 13, CH_PIC_PROTO_INLINE);
    uint32_t brNotPI = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPIZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPIZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPIM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPIM, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPI = e_b_raw(b, 0);

    /* CH_PIC_PROTO_OVERFLOW (23) */
    patch_b19_local(b, brNotPI, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_OVERFLOW);
    uint32_t brNotPO = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPOZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPOZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPOM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPOM, FIX_BC19, TGT_COLD, coldIdx);
    e_lsr32(b, 16, 15, 16);
    e_walk_proto_hops(jc, b, 9, 16, coldIdx);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_ldr32(b, 9, 9, (uint32_t)offsetof(ChObjectCell, overflow));
    uint32_t brPONoOvf = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPONoOvf, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChSmallValueArrayCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPO = e_b_raw(b, 0);

    /* CH_PIC_PROTO_DEEP_INLINE (22) */
    patch_b19_local(b, brNotPO, b->len);
    e_cmp32_imm(b, 13, CH_PIC_PROTO_DEEP_INLINE);
    uint32_t brNotPD = e_bcond_raw(b, A64_NE, 0);
    e_ldr32(b, 9, 10, (uint32_t)offsetof(ChObjectCell, proto));
    uint32_t brPDZ = e_cbz32_raw(b, 9, 0);
    jc_add_fixup(jc, 0, brPDZ, FIX_BC19, TGT_COLD, coldIdx);
    e_ldr32(b, 16, 14, (uint32_t)offsetof(ChPicEntry, aux));
    e_cmp32(b, 9, 16);
    uint32_t brPDM = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brPDM, FIX_BC19, TGT_COLD, coldIdx);
    e_lsr32(b, 16, 15, 16);
    e_walk_proto_hops(jc, b, 9, 16, coldIdx);
    e_and32_ffff(b, 15, 15);
    e_add64_uxtw(b, 9, R_CAGE, 9, 0);
    e_add64_imm(b, 9, 9, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);
    uint32_t brHitPD = e_b_raw(b, 0);

    /* CH_PIC_OWN_INLINE (1) */
    patch_b19_local(b, brNotPD, b->len);
    e_cmp32_imm(b, 13, CH_PIC_OWN_INLINE);
    uint32_t brNotOwn = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotOwn, FIX_BC19, TGT_COLD, coldIdx);
    e_add64_imm(b, 9, 10, (uint32_t)sizeof(ChObjectCell));
    e_ldr32_idx(b, 0, 9, 15);

    /* Unpack closure SV and call directly via fastEntry +128! */
    uint32_t callSvBlk = b->len;
    patch_b26_local(b, brMHitPI, callSvBlk);
    patch_b26_local(b, brMHitPD, callSvBlk);
    patch_b26_local(b, brMHitPO, callSvBlk);
    patch_b26_local(b, brHitPI, callSvBlk);
    patch_b26_local(b, brHitPO, callSvBlk);
    patch_b26_local(b, brHitPD, callSvBlk);
    e_and32_7(b, 9, 0);
    e_cmp32_imm(b, 9, CH_STAG_CLOSURE);
    uint32_t brNotCl = e_bcond_raw(b, A64_NE, 0);
    jc_add_fixup(jc, 0, brNotCl, FIX_BC19, TGT_COLD, coldIdx);
    e_and32_not7(b, 0, 0);
    e_movk64(b, 0, 0xFFFDu, 3);
    e_emit_direct_call(jc, b, dst, recvReg + 1u, argc, coldIdx);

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

/* -------------------------------------------------------------------------
 * Main ARM64 Function Compiler
 * ------------------------------------------------------------------------- */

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
            }
            pc += jit_insn_words(op);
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
    jc.usesConsts = usesConsts;
    jc.hasIntLoop = hasIntLoop;
    jc.hasDoubleLoop = hasDoubleLoop;
    jc.hasLoopOpt = (numLoops > 0u) ? 1 : 0;
    jc.hasTry = hasTry;
    /* Frame size for fastEntry (16-byte aligned; ZERO callee-saved FP regs!):
     *   !hasLoopOpt: 80 bytes ([0..15]=x29,30; [16..31]=x20,22; [32..39]=x25; [48..63]=scratch)
     *    hasLoopOpt: 96 bytes ([0..47]=same;   [48..63]=x21,24; [64..79]=scratch) */
    if (jc.hasLoopOpt) {
        jc.frameBytes = 96u;
        jc.scratch0Off = 64u;
    } else {
        jc.frameBytes = 80u;
        jc.scratch0Off = 48u;
    }
    jc.arrStackOff = 0u;

    if (!jc.pcOff || !genericPcOff || jc.mainB.oom || jc.coldB.oom) {
        free(canon); free(isTarget); free(jc.pcOff); free(genericPcOff);
        jb_free(&jc.mainB); jb_free(&jc.coldB);
        return 0;
    }
    for (uint32_t i = 0; i <= codeLen; i++) {
        jc.pcOff[i] = 0xFFFFFFFFu;
        genericPcOff[i] = 0xFFFFFFFFu;
    }

    /* --- Cold Shared Epilogue (fastEntry return: w0=status, x1=retVal) --- */
    jc.retEpilColdIdx = jc.coldB.len;
    if (jc.hasLoopOpt) {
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
        e_imm32(&jc.coldB, 10, (uint32_t)offsetof(ChCallFrame, tryStack));
        e_add64_reg(&jc.coldB, 10, R_FP, 10);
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
    if (jc.hasLoopOpt) {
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
    kn_clear_all(&jc);
    uint32_t pc = 0;
    while (pc < codeLen && !jc.fail && !jc.mainB.oom && !jc.coldB.oom) {
        if (isTarget[pc]) kn_clear_all(&jc);
        jc.pcOff[pc] = b->len;

        /* If this PC is the header of a promoted numeric loop, emit preheader + spec body FIRST! */
        for (uint32_t li = 0; li < numLoops; li++) {
            if (loops[li].hdrPc == pc) {
                if (loops[li].isIntLoop) {
                    jit_emit_int_loop(&jc, b, &loops[li], fm, canon, isTarget, genericFixups, &genericFixCount);
                } else {
                    jit_emit_promoted_loop(&jc, b, &loops[li], fm, canon, isTarget, genericFixups, &genericFixCount);
                }
                kn_clear_all(&jc);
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
                    pc += 2u;
                    continue;
                }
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

                if (rb <= 8u && (rc == CH_ELEM_PACKED_DOUBLE || rc == CH_ELEM_PACKED_SV)) {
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

            case CH_OP_GET_PROP: {
                pc++;
                uint32_t ext = canon[pc];
                jit_emit_get_prop_pic(&jc, b, a, rb, ext & 0xFFFFu, ext >> 16, fm, vm);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_SET_PROP: {
                pc++;
                uint32_t ext = canon[pc];
                uint32_t rawAtom = (ext & 0xFFFFu) | (rc != 0u ? 0x80000000u : 0u);
                jit_emit_set_prop_pic(&jc, b, a, rb, rawAtom, ext >> 16, fm, vm);
                break;
            }

            case CH_OP_GET_ELEM: {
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
                e_fcvtzu_x_d(b, 11, 1);
                e_ucvtf_d_x(b, 2, 11);
                e_fcmp(b, 1, 2);
                uint32_t br3 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, br3, FIX_BC19, TGT_COLD, coldIdx);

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

                e_ldr32(b, 14, 10, (uint32_t)offsetof(ChCellHeader, extra));
                e_cmp64(b, 13, 14);
                uint32_t brOob = e_bcond_raw(b, A64_HS, 0);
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
                e_emit_wb_guard(&jc, b, 12, coldIdx);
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
                break;
            }

            case CH_OP_GET_LENGTH: {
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
                e_emit_wb_guard(&jc, b, 12, coldIdx);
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
                    vm->funcs[gfn].numUpvalues <= 8u) {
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
                e_emit_wb_guard(&jc, b, 12, coldIdx);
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
                e_emit_wb_guard(&jc, b, 12, coldIdx);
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

                /* Dynamic GC-safe check covering ALL 4 global PIC kinds:
                 *   CH_PIC_OWN_OVERFLOW (2), CH_PIC_OWN_INLINE (1),
                 *   CH_PIC_GLOBAL_LEX_OVERFLOW (8), CH_PIC_GLOBAL_LEX_INLINE (7) */
                if (fm->ics != NULL && icIdx < fm->numIcs) {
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
                    e_emit_wb_guard(&jc, b, 12, coldIdx);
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
                    e_emit_wb_guard(&jc, b, 12, coldIdx);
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

                e_load_reg(b, 0, rb);
                e_mov64(b, 1, R_UNDEF);
                e_emit_direct_call(&jc, b, a, rb + 1u, rc, coldIdx);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_CALL_THIS: {
                uint32_t coldIdx = jc.coldB.len;
                e_mov64(&jc.coldB, 0, R_VM);
                e_mov64(&jc.coldB, 1, R_FP);
                e_imm32(&jc.coldB, 2, jc.numRegs);
                e_load_reg(&jc.coldB, 3, rb);
                e_load_reg(&jc.coldB, 4, rb + 1u);
                uint32_t argByteOff = (rb + 2u) * 8u;
                if (argByteOff <= 0xFFFu) e_add64_imm(&jc.coldB, 5, R_REGS, argByteOff);
                else { e_imm32(&jc.coldB, 5, argByteOff); e_add64_reg(&jc.coldB, 5, R_REGS, 5); }
                e_imm32(&jc.coldB, 6, rc);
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
                break;
            }

            case CH_OP_CALL_METHOD: {
                pc++;
                uint32_t ext = canon[pc];
                jit_emit_call_method_pic(&jc, b, a, rb, rc, ext & 0xFFFFu, ext >> 16, fm, vm);
                kn_clr(&jc, a);
                break;
            }

            case CH_OP_CONSTRUCT: {
                /* Inline nursery object alloc + direct JIT fastEntry(+128) constructor call! */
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

                /* 1. Check !gcStress && !hasFuelLimit && aotDepth < CH_AOT_MAX_DEPTH */
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                uint32_t brGc = e_cbnz32_raw(b, 9, 0);
                jc_add_fixup(&jc, 0, brGc, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                uint32_t brFu = e_cbnz32_raw(b, 9, 0);
                jc_add_fixup(&jc, 0, brFu, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_cmp32_imm(b, 14, CH_AOT_MAX_DEPTH);
                uint32_t brDp = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brDp, FIX_BC19, TGT_COLD, coldIdx);

                /* 2. Check ctor is a constructible closure with cached cl.env proto */
                e_load_reg(b, 0, rb); /* x0 = ctor */
                e_lsr64(b, 9, 0, 48);
                e_cmp32_val(b, 9, 0xFFFDu, 10);
                uint32_t brNc = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNc, FIX_BC19, TGT_COLD, coldIdx);
                e_mov32(b, 2, 0); /* w2 = clOff */
                uint32_t brClZ = e_cbz32_raw(b, 2, 0);
                jc_add_fixup(&jc, 0, brClZ, FIX_BC19, TGT_COLD, coldIdx);
                e_add64_uxtw(b, 10, R_CAGE, 2, 0);
                e_ldr8(b, 9, 10, (uint32_t)offsetof(ChCellHeader, flags));
                e_tst32_0x80(b, 9); /* CH_FLAG_NON_CTOR */
                uint32_t brNonCtor = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brNonCtor, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr32(b, 5, 10, (uint32_t)offsetof(ChClosureCell, env)); /* w5 = proto */
                uint32_t brNoEnv = e_cbz32_raw(b, 5, 0);
                jc_add_fixup(&jc, 0, brNoEnv, FIX_BC19, TGT_COLD, coldIdx);

                /* 3. Check calleeFnId < numFuncs, pad1 == padFast, !DERIVED_CTOR, CH_FUNC_FLAG_JIT, ctorInlineCap <= 8 */
                e_ldr32(b, 3, 10, (uint32_t)offsetof(ChCellHeader, extra)); /* w3 = fnId */
                e_ldr32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
                e_cmp32(b, 3, 9);
                uint32_t brFid = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brFid, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(b, 11, R_VM, (uint32_t)offsetof(ChVmState, funcs));
                e_imm32(b, 12, (uint32_t)sizeof(ChFuncMeta));
                e_madd64(b, 11, 3, 12, 11); /* x11 = cfm */
                e_ldr16(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad1));
                e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, padFast));
                e_cmp32(b, 9, 10);
                uint32_t brP1 = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brP1, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr8(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, pad0));
                e_tst32_0x02(b, 9); /* CH_FUNC_FLAG_DERIVED_CTOR */
                uint32_t brDer = e_bcond_raw(b, A64_NE, 0);
                jc_add_fixup(&jc, 0, brDer, FIX_BC19, TGT_COLD, coldIdx);
                e_tst32_0x80(b, 9); /* CH_FUNC_FLAG_JIT */
                uint32_t brNoJit = e_bcond_raw(b, A64_EQ, 0);
                jc_add_fixup(&jc, 0, brNoJit, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr64(b, 16, 11, (uint32_t)offsetof(ChFuncMeta, aotFn));
                uint32_t brNoFn = e_cbz64_raw(b, 16, 0);
                jc_add_fixup(&jc, 0, brNoFn, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(b, 9, 11, (uint32_t)offsetof(ChFuncMeta, ctorInlineCap));
                e_cmp32_imm(b, 9, CH_CTOR_INLINE_DEFAULT);
                uint32_t brBigCap = e_bcond_raw(b, A64_HI, 0);
                jc_add_fixup(&jc, 0, brBigCap, FIX_BC19, TGT_COLD, coldIdx);

                /* 4. Check frame/reg bounds and nursery space (48 bytes for cap=8) BEFORE mutating nurseryPtr! */
                e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
                e_add64_reg(b, 12, R_FP, 12); /* x12 = nxt */
                e_ldr64(b, 9, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
                e_cmp64(b, 12, 9);
                uint32_t brFr = e_bcond_raw(b, A64_HS, 0);
                jc_add_fixup(&jc, 0, brFr, FIX_BC19, TGT_COLD, coldIdx);
                e_ldr16(b, 4, 11, (uint32_t)offsetof(ChFuncMeta, numRegs));
                uint32_t callerRegBytes = jc.numRegs * 8u;
                if (callerRegBytes <= 0xFFFu) e_add64_imm(b, 13, R_REGS, callerRegBytes);
                else { e_imm32(b, 13, callerRegBytes); e_add64_reg(b, 13, R_REGS, 13); }
                e_add64_uxtw(b, 9, 13, 4, 3);
                e_ldr64(b, 10, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
                e_cmp64(b, 9, 10);
                uint32_t brRg = e_bcond_raw(b, A64_HI, 0);
                jc_add_fixup(&jc, 0, brRg, FIX_BC19, TGT_COLD, coldIdx);
                if (rc > 0u) {
                    e_cmp32_val(b, 4, rc, 9);
                    uint32_t brAr = e_bcond_raw(b, A64_LO, 0);
                    jc_add_fixup(&jc, 0, brAr, FIX_BC19, TGT_COLD, coldIdx);
                }

                const uint32_t ctorObjSize = (uint32_t)(sizeof(ChObjectCell) + CH_CTOR_INLINE_DEFAULT * 4u); /* 48 */
                e_ldr32(b, 6, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr)); /* w6 = objOff */
                e_add32_imm(b, 9, 6, ctorObjSize);
                e_ldr32(b, 10, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                e_cmp32(b, 9, 10);
                uint32_t brOom = e_bcond_raw(b, A64_HI, 0);
                jc_add_fixup(&jc, 0, brOom, FIX_BC19, TGT_COLD, coldIdx);

                /* 5. Commit nursery alloc & initialize ChObjectCell(cap=8, proto=cl.env) */
                e_str32(b, 9, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                e_add64_uxtw(b, 10, R_CAGE, 6, 0);
                uint64_t objHdr = (uint64_t)CH_CELL_OBJECT | ((uint64_t)CH_CTOR_INLINE_DEFAULT << 16);
                e_imm64(b, 9, objHdr);
                e_str64(b, 9, 10, 0);
                e_str32(b, R_ZR, 10, (uint32_t)offsetof(ChObjectCell, overflow));
                e_str32(b, 5, 10, (uint32_t)offsetof(ChObjectCell, proto));
                uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                e_imm64(b, 9, undef2);
                for (uint32_t s = 0; s < CH_CTOR_INLINE_DEFAULT; s += 2u) {
                    e_str64(b, 9, 10, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                }
                e_mov32(b, 1, 6);
                e_movk64(b, 1, 0xFFFEu, 3); /* x1 = newObj (thisVal) */

                /* 6. Copy args + fill remaining callee regs with UNDEFINED */
                for (uint32_t k = 0; k < rc; k++) {
                    e_load_reg(b, 9, rb + 1u + k);
                    e_str64(b, 9, 13, k * 8u);
                }
                e_imm32(b, 9, rc);
                e_cmp32(b, 9, 4);
                uint32_t brFillSkip = e_bcond_raw(b, A64_HS, 0);
                uint32_t fillLoop = b->len;
                e_str64_idx(b, R_UNDEF, 13, 9);
                e_add32_imm(b, 9, 9, 1);
                e_cmp32(b, 9, 4);
                e_bcond_raw(b, A64_LO, (int32_t)fillLoop - (int32_t)b->len);
                patch_b19_local(b, brFillSkip, b->len);

                /* 7. Populate nxt frame & call fastEntry(+128) directly! */
                e_str64(b, 13, 12, (uint32_t)offsetof(ChCallFrame, regs));
                if (argByteOff <= 0xFFFu) e_add64_imm(b, 9, R_REGS, argByteOff);
                else { e_imm32(b, 9, argByteOff); e_add64_reg(b, 9, R_REGS, 9); }
                e_str64(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argPtr));
                e_str32(b, 3, 12, (uint32_t)offsetof(ChCallFrame, fnId));
                e_str32(b, 2, 12, (uint32_t)offsetof(ChCallFrame, closure));
                e_str64(b, 1, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
                e_str64(b, 0, 12, (uint32_t)offsetof(ChCallFrame, newTarget));
                e_imm32(b, 9, rc);
                e_str16(b, 9, 12, (uint32_t)offsetof(ChCallFrame, argc));
                e_str8(b, R_ZR, 12, (uint32_t)offsetof(ChCallFrame, tryDepth));

                e_str64(b, 12, R_VM, (uint32_t)offsetof(ChVmState, fp));
                e_add32_imm(b, 14, 14, 1);
                e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

                e_add64_imm(b, 16, 16, CH_JIT_FAST_ENTRY_BYTES);
                e_mov64(b, 0, 12);
                e_mov64(b, 1, 13);
                e_blr(b, 16);

                /* Reload potentially GC-relocated instVal from nxt->thisVal BEFORE popping vm->fp! */
                e_imm32(b, 12, (uint32_t)sizeof(ChCallFrame));
                e_add64_reg(b, 12, R_FP, 12);
                e_ldr64(b, 10, 12, (uint32_t)offsetof(ChCallFrame, thisVal));
                e_ldr32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_sub32_imm(b, 14, 14, 1);
                e_str32(b, 14, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
                e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

                e_check_status_cold(&jc, b, 0);
                /* If ctor returned object (0xFFFE) or closure (0xFFFD), use retVal; else use instVal (x10) */
                e_lsr64(b, 9, 1, 48);
                e_cmp32_val(b, 9, 0xFFFEu, 11);
                uint32_t brRetObj = e_bcond_raw(b, A64_EQ, 0);
                e_cmp32_val(b, 9, 0xFFFDu, 11);
                uint32_t brRetCl = e_bcond_raw(b, A64_EQ, 0);
                e_mov64(b, 1, 10);
                patch_b19_local(b, brRetObj, b->len);
                patch_b19_local(b, brRetCl, b->len);
                e_store_reg(b, 1, a);
                jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                kn_clr(&jc, a);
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
                break;

            case CH_OP_ENTER_TRY: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                e_ldr8(b, 9, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                e_cmp32_imm(b, 9, CH_MAX_TRY_DEPTH);
                uint32_t brFull = e_bcond_raw(b, A64_HS, 0);
                e_add32_imm(b, 10, 9, 1);
                e_str8(b, 10, R_FP, (uint32_t)offsetof(ChCallFrame, tryDepth));
                e_imm32(b, 11, (uint32_t)offsetof(ChCallFrame, tryStack));
                e_add64_reg(b, 11, R_FP, 11);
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
                } else if (rb == 2u) {
                    e_ldr32(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    e_movk64(b, 0, 0xFFFDu, 3);
                    e_store_reg(b, 0, a);
                } else if (rb != 0u) {
                    e_ldr64(b, 0, R_FP, (uint32_t)offsetof(ChCallFrame, thisVal));
                    e_store_reg(b, 0, a);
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
                    e_lsr64(b, 9, 0, 48);
                    e_cmp32_val(b, 9, 0xFFFEu, 10);
                    uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                    e_cmp32_val(b, 9, 0xFFFDu, 10);
                    uint32_t brCold = e_bcond_raw(b, A64_NE, 0);
                    jc_add_fixup(&jc, 0, brCold, FIX_BC19, TGT_COLD, coldIdx);
                    patch_b19_local(b, brObj, b->len);
                    e_store_reg(b, 0, a);
                    jc_add_fixup(&jc, 1, brBack, FIX_B26, TGT_MAIN, b->len);
                }
                kn_clr(&jc, a);
                break;

            case CH_OP_INSTANCEOF:
                e_mov64(b, 0, R_VM);
                e_load_reg(b, 1, rb);
                e_load_reg(b, 2, rc);
                e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, instanceOf));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                break;

            case CH_OP_SET_PROTO:
                e_mov64(b, 0, R_VM);
                e_load_reg(b, 1, a);
                e_load_reg(b, 2, rb);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, setProto));
                e_check_status_cold(&jc, b, 0);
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
                break;

            case CH_OP_LOAD_ARGUMENTS:
                e_mov64(b, 0, R_VM);
                e_mov64(b, 1, R_FP);
                e_imm32(b, 2, bx);
                e_add64_imm(b, 3, R_SP, jc.scratch0Off);
                e_call_helper(b, (uint32_t)offsetof(ChJitHelpers, loadArguments));
                e_check_status_cold(&jc, b, 0);
                e_ldr64(b, 0, R_SP, jc.scratch0Off);
                e_store_reg(b, 0, a);
                kn_clr(&jc, a);
                break;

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
