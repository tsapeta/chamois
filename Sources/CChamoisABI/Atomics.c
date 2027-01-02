/*
 * Native C11 ECMAScript Atomics operations, validation, interpreter/AOT fast paths,
 * and cross-VM FIFO wait/notify registry (Atomics.c).
 *
 * All cage cell reads/writes use memcpy (strict-aliasing & Clang UBSan clean).
 */

#include "include/Atomics.h"
#include "include/BigInt.h"
#include "include/ChamoisPlatform.h"
#include "include/ChamoisSync.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif

/* ---- TypedArray Validation & Element Resolution ---- */

static inline uint32_t ch_atomics_elem_size(uint32_t kind, int waitable) {
    if (waitable) {
        if (kind == CH_TA_INT32) return 4u;
        if (kind == CH_TA_BIGINT64) return 8u;
        return 0u;
    }
    switch (kind) {
    case CH_TA_INT8:
    case CH_TA_UINT8:
        return 1u;
    case CH_TA_INT16:
    case CH_TA_UINT16:
        return 2u;
    case CH_TA_INT32:
    case CH_TA_UINT32:
        return 4u;
    case CH_TA_BIGINT64:
    case CH_TA_BIGUINT64:
        return 8u;
    default:
        return 0u;
    }
}

ChAtomicsValidateStatus ch_atomics_validate_ta(
    const uint8_t *cage,
    uint64_t val,
    int waitable,
    int requireShared,
    int forWrite,
    ChAtomicTaInfo *outInfo
) {
    if (!ch_is_object(val)) return CH_ATOMIC_ERR_NOT_TA;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return CH_ATOMIC_ERR_NOT_TA;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (ta.header.kind != CH_CELL_TYPED_ARRAY) return CH_ATOMIC_ERR_NOT_TA;
    const uint32_t kind = ta.header.aux;
    const uint32_t esz = ch_atomics_elem_size(kind, waitable);
    if (esz == 0u) return CH_ATOMIC_ERR_NOT_INT_TA;
    if (ta.buffer == 0u) return CH_ATOMIC_ERR_NO_BUFFER;

    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    const uint32_t isShared = (ab.header.aux & CH_AB_AUX_SHARED) != 0u ? 1u : 0u;
    if (requireShared && !isShared) return CH_ATOMIC_ERR_NOT_SHARED;
    if (forWrite && (ab.header.aux & CH_AB_AUX_IMMUTABLE) != 0u) return CH_ATOMIC_ERR_IMMUTABLE;
    if ((ab.header.flags & CH_FLAG_DETACHED) != 0u) return CH_ATOMIC_ERR_DETACHED;

    uint32_t liveLen;
    if ((ab.header.flags & CH_FLAG_AB_RESIZABLE) != 0u) {
        const uint32_t curBytes = ab.header.extra;
        if (ta.byteOffset > curBytes) return CH_ATOMIC_ERR_OOB;
        if ((ta.header.flags & CH_FLAG_VIEW_AUTO_LEN) != 0u) {
            liveLen = (curBytes - ta.byteOffset) / esz;
        } else {
            if ((uint64_t)ta.byteOffset + (uint64_t)ta.header.extra * (uint64_t)esz > (uint64_t)curBytes) {
                return CH_ATOMIC_ERR_OOB;
            }
            liveLen = ta.header.extra;
        }
    } else {
        liveLen = ta.header.extra;
    }

    if (outInfo != NULL) {
        outInfo->kind = kind;
        outInfo->elemSize = esz;
        outInfo->liveLen = liveLen;
        outInfo->isShared = isShared;
    }
    return CH_ATOMIC_ERR_OK;
}

int ch_atomics_resolve_ptr(
    const uint8_t *cage,
    uint64_t taVal,
    size_t index,
    uint32_t elemSize,
    ChAtomicElemLoc *outLoc
) {
    if (!ch_is_object(taVal)) return 0;
    const uint32_t off = ch_as_ptr(taVal);
    if (off == 0u) return 0;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + off, sizeof(ta));
    if (ta.buffer == 0u) return 0;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    if ((ab.header.flags & CH_FLAG_DETACHED) != 0u || ab.data == NULL) return 0;
    const uint32_t liveLen = ch_typed_array_live_len(cage, off);
    if (index >= (size_t)liveLen) return 0;
    const size_t byteOff = (size_t)ta.byteOffset + index * (size_t)elemSize;
    if (byteOff + (size_t)elemSize > (size_t)ab.header.extra) return 0;
    outLoc->ptr = (void *)(ab.data + byteOff);
    outLoc->baseAddr = (uintptr_t)ab.data;
    outLoc->byteOffset = byteOff;
    return 1;
}

/* ---- Size-Dispatched Seq-Cst Atomic Primitives ---- */

uint64_t ch_atomics_elem_load(const void *ptr, uint32_t elemSize) {
    switch (elemSize) {
    case 1u: return (uint64_t)ch_atomic_load_u8(ptr);
    case 2u: return (uint64_t)ch_atomic_load_u16(ptr);
    case 4u: return (uint64_t)ch_atomic_load_u32(ptr);
    default: return ch_atomic_load_u64(ptr);
    }
}

void ch_atomics_elem_store(void *ptr, uint32_t elemSize, uint64_t val) {
    switch (elemSize) {
    case 1u: ch_atomic_store_u8(ptr, (uint8_t)val); break;
    case 2u: ch_atomic_store_u16(ptr, (uint16_t)val); break;
    case 4u: ch_atomic_store_u32(ptr, (uint32_t)val); break;
    default: ch_atomic_store_u64(ptr, val); break;
    }
}

uint64_t ch_atomics_elem_rmw(void *ptr, uint32_t elemSize, int32_t op, uint64_t val) {
    switch (elemSize) {
    case 1u: return (uint64_t)ch_atomic_rmw_u8(ptr, op, (uint8_t)val);
    case 2u: return (uint64_t)ch_atomic_rmw_u16(ptr, op, (uint16_t)val);
    case 4u: return (uint64_t)ch_atomic_rmw_u32(ptr, op, (uint32_t)val);
    default: return ch_atomic_rmw_u64(ptr, op, val);
    }
}

uint64_t ch_atomics_elem_cmpxchg(void *ptr, uint32_t elemSize, uint64_t expected, uint64_t replacement) {
    switch (elemSize) {
    case 1u: return (uint64_t)ch_atomic_cmpxchg_u8(ptr, (uint8_t)expected, (uint8_t)replacement);
    case 2u: return (uint64_t)ch_atomic_cmpxchg_u16(ptr, (uint16_t)expected, (uint16_t)replacement);
    case 4u: return (uint64_t)ch_atomic_cmpxchg_u32(ptr, (uint32_t)expected, (uint32_t)replacement);
    default: return ch_atomic_cmpxchg_u64(ptr, expected, replacement);
    }
}

/* ---- Interpreter / AOT Fast Path ---- */

static inline double ch_atomics_to_int_or_inf(double d) {
    if (isnan(d) || d == 0.0) return 0.0;
    if (!isfinite(d)) return d;
    const double t = trunc(d);
    return t == 0.0 ? 0.0 : t;
}

static inline int ch_atomics_alloc_bigint(ChVmState *vm, uint64_t rawU64, int isSigned, uint64_t *out) {
    int isNeg = 0;
    uint64_t mag = rawU64;
    if (isSigned && (int64_t)rawU64 < 0) {
        isNeg = 1;
        mag = 0ULL - rawU64;
    }
    const uint32_t limbs = mag == 0ULL ? 0u : 1u;
    const uint32_t sz = (uint32_t)((sizeof(ChBigIntCell) + (size_t)limbs * 8u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + sz > vm->nurseryEnd || off + sz < off) return 0;
    vm->nurseryPtr = off + sz;
    ChBigIntCell cell;
    cell.header.kind = CH_CELL_BIGINT;
    cell.header.flags = vm->allocFlags;
    cell.header.aux = (uint16_t)(isNeg ? 1u : 0u);
    cell.header.extra = limbs;
    memcpy(vm->cageBase + off, &cell, sizeof(cell));
    if (limbs != 0u) memcpy(vm->cageBase + off + sizeof(ChBigIntCell), &mag, 8u);
    *out = CH_PTAG_CELL | (uint64_t)off;
    return 1;
}

static inline int ch_atomics_box_result(ChVmState *vm, uint32_t kind, uint64_t rawU64, uint64_t *out) {
    switch (kind) {
    case CH_TA_INT8:    *out = ch_f64_to_u64((double)(int8_t)rawU64); return 1;
    case CH_TA_UINT8:   *out = ch_f64_to_u64((double)(uint8_t)rawU64); return 1;
    case CH_TA_INT16:   *out = ch_f64_to_u64((double)(int16_t)rawU64); return 1;
    case CH_TA_UINT16:  *out = ch_f64_to_u64((double)(uint16_t)rawU64); return 1;
    case CH_TA_INT32:   *out = ch_f64_to_u64((double)(int32_t)rawU64); return 1;
    case CH_TA_UINT32:  *out = ch_f64_to_u64((double)(uint32_t)rawU64); return 1;
    case CH_TA_BIGINT64:  return ch_atomics_alloc_bigint(vm, rawU64, 1, out);
    case CH_TA_BIGUINT64: return ch_atomics_alloc_bigint(vm, rawU64, 0, out);
    default: return 0;
    }
}

static inline int ch_atomics_coerce_fast(
    const uint8_t *cage,
    uint64_t arg,
    int isBigInt,
    uint64_t *outBits,
    double *outIntOrInf
) {
    if (isBigInt) {
        if (!ch_bigint_is_cell(cage, arg)) return 0;
        *outBits = ch_bigint_to_uint64_trunc(cage, arg);
        return 1;
    }
    if (arg == CH_ETAG_UNDEFINED) {
        *outBits = 0u;
        if (outIntOrInf != NULL) *outIntOrInf = 0.0;
        return 1;
    }
    if (!ch_is_number(arg)) return 0;
    const double ti = ch_atomics_to_int_or_inf(ch_u64_to_f64(arg));
    *outBits = (uint64_t)ch_f64_to_u32(ti);
    if (outIntOrInf != NULL) *outIntOrInf = ti;
    return 1;
}

int ch_atomics_call_fast(
    ChVmState *vm,
    uint32_t subOp,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (subOp == CH_ATOMICS_OP_IS_LOCK_FREE) {
        if (argc == 0u || args[0] == CH_ETAG_UNDEFINED) {
            *out = CH_ETAG_FALSE;
            return 1;
        }
        if (!ch_is_number(args[0])) return 0;
        const double n = ch_atomics_to_int_or_inf(ch_u64_to_f64(args[0]));
        *out = (n == 1.0 || n == 2.0 || n == 4.0 || n == 8.0) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return 1;
    }
    if (subOp == CH_ATOMICS_OP_PAUSE) {
        int count = 0;
        if (argc > 0u && args[0] != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(args[0])) return 0;
            const double d = ch_u64_to_f64(args[0]);
            if (!isfinite(d) || trunc(d) != d) return 0;
            if (d > 1024.0) count = 1024;
            else if (d > 0.0) count = (int)d;
        }
        for (int i = 0; i < count; i++) ch_atomic_pause();
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }

    if (argc == 0u) return 0;
    const uint8_t *const cage = vm->cageBase;
    const int forWrite = (subOp != CH_ATOMICS_OP_LOAD);
    ChAtomicTaInfo info;
    if (ch_atomics_validate_ta(cage, args[0], 0, 0, forWrite, &info) != CH_ATOMIC_ERR_OK) return 0;

    uint32_t index = 0u;
    if (argc > 1u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        const double raw = ch_u64_to_f64(args[1]);
        if (isnan(raw) || raw == 0.0) {
            index = 0u;
        } else if (!isfinite(raw)) {
            return 0;
        } else {
            const double t = trunc(raw);
            if (t < 0.0 || t >= (double)info.liveLen) return 0;
            index = (uint32_t)t;
        }
    }
    if (index >= info.liveLen) return 0;

    ChAtomicElemLoc loc;
    if (!ch_atomics_resolve_ptr(cage, args[0], (size_t)index, info.elemSize, &loc)) return 0;

    const int isBigInt = (info.elemSize == 8u);
    /* Pre-check nursery space for BigInt return values BEFORE any mutating atomic op
     * so fallback to Swift can never double-execute an RMW or compareExchange. */
    if (isBigInt && subOp != CH_ATOMICS_OP_STORE) {
        const uint32_t maxBiSz = (uint32_t)((sizeof(ChBigIntCell) + 8u + 7u) & ~(size_t)7u);
        if (vm->gcStress != 0 || vm->nurseryPtr + maxBiSz > vm->nurseryEnd || vm->nurseryPtr + maxBiSz < vm->nurseryPtr) {
            return 0;
        }
    }

    if (subOp == CH_ATOMICS_OP_LOAD) {
        const uint64_t raw = ch_atomics_elem_load(loc.ptr, info.elemSize);
        return ch_atomics_box_result(vm, info.kind, raw, out);
    }

    if (subOp == CH_ATOMICS_OP_STORE) {
        const uint64_t valArg = argc > 2u ? args[2] : CH_ETAG_UNDEFINED;
        uint64_t storeBits = 0u;
        double retNum = 0.0;
        if (!ch_atomics_coerce_fast(cage, valArg, isBigInt, &storeBits, &retNum)) return 0;
        ch_atomics_elem_store(loc.ptr, info.elemSize, storeBits);
        *out = isBigInt ? valArg : ch_f64_to_u64(retNum);
        return 1;
    }

    if (subOp == CH_ATOMICS_OP_COMPARE_EXCHANGE) {
        const uint64_t expArg = argc > 2u ? args[2] : CH_ETAG_UNDEFINED;
        const uint64_t repArg = argc > 3u ? args[3] : CH_ETAG_UNDEFINED;
        uint64_t expBits = 0u, repBits = 0u;
        if (!ch_atomics_coerce_fast(cage, expArg, isBigInt, &expBits, NULL)) return 0;
        if (!ch_atomics_coerce_fast(cage, repArg, isBigInt, &repBits, NULL)) return 0;
        const uint64_t oldVal = ch_atomics_elem_cmpxchg(loc.ptr, info.elemSize, expBits, repBits);
        return ch_atomics_box_result(vm, info.kind, oldVal, out);
    }

    if (subOp <= CH_ATOMICS_OP_EXCHANGE) {
        const uint64_t valArg = argc > 2u ? args[2] : CH_ETAG_UNDEFINED;
        uint64_t valBits = 0u;
        if (!ch_atomics_coerce_fast(cage, valArg, isBigInt, &valBits, NULL)) return 0;
        const uint64_t oldVal = ch_atomics_elem_rmw(loc.ptr, info.elemSize, (int32_t)subOp, valBits);
        return ch_atomics_box_result(vm, info.kind, oldVal, out);
    }

    return 0;
}

/* ---- Cross-VM FIFO Wait / Notify Registry ---- */

typedef struct ChAtomicWaiter {
    uintptr_t bufAddr;
    size_t byteOffset;
    uint32_t vmId;
    uint8_t isAsync;
    uint8_t notified;
    uint8_t aborted;
    uint8_t hasDeadline;
    uint64_t deadlineNs;
    uint64_t waiterId;
    ChCondition *cond;
    struct ChAtomicWaiter *prev;
    struct ChAtomicWaiter *next;
} ChAtomicWaiter;

typedef struct ChAtomicReadyNode {
    uint32_t vmId;
    uint32_t outcome;
    uint64_t waiterId;
    struct ChAtomicReadyNode *next;
} ChAtomicReadyNode;

#if defined(_WIN32)
static SRWLOCK g_atomic_lock = SRWLOCK_INIT;
static inline void ch_atomic_reg_lock(void) { AcquireSRWLockExclusive(&g_atomic_lock); }
static inline void ch_atomic_reg_unlock(void) { ReleaseSRWLockExclusive(&g_atomic_lock); }
#else
static pthread_mutex_t g_atomic_lock = PTHREAD_MUTEX_INITIALIZER;
static inline void ch_atomic_reg_lock(void) { pthread_mutex_lock(&g_atomic_lock); }
static inline void ch_atomic_reg_unlock(void) { pthread_mutex_unlock(&g_atomic_lock); }
#endif

static uint64_t g_next_waiter_id = 1u;
static ChAtomicWaiter *g_wait_head = NULL;
static ChAtomicWaiter *g_wait_tail = NULL;
static ChAtomicReadyNode *g_ready_head = NULL;
static ChAtomicReadyNode *g_ready_tail = NULL;

static inline void ch_waiter_link(ChAtomicWaiter *w) {
    w->prev = g_wait_tail;
    w->next = NULL;
    if (g_wait_tail != NULL) g_wait_tail->next = w;
    else g_wait_head = w;
    g_wait_tail = w;
}

static inline void ch_waiter_unlink(ChAtomicWaiter *w) {
    if (w->prev != NULL) w->prev->next = w->next;
    else g_wait_head = w->next;
    if (w->next != NULL) w->next->prev = w->prev;
    else g_wait_tail = w->prev;
    w->prev = NULL;
    w->next = NULL;
}

static void ch_ready_push(uint32_t vmId, uint64_t waiterId, uint32_t outcome) {
    ChAtomicReadyNode *node = (ChAtomicReadyNode *)malloc(sizeof(ChAtomicReadyNode));
    if (node == NULL) return;
    node->vmId = vmId;
    node->outcome = outcome;
    node->waiterId = waiterId;
    node->next = NULL;
    if (g_ready_tail != NULL) g_ready_tail->next = node;
    else g_ready_head = node;
    g_ready_tail = node;
}

static size_t ch_ready_drain_vm_locked(
    uint32_t vmId,
    ChAtomicReadyItem *stackOut,
    size_t stackCap,
    ChAtomicReadyItem **outHeap
) {
    *outHeap = NULL;
    size_t count = 0u;
    for (ChAtomicReadyNode *n = g_ready_head; n != NULL; n = n->next) {
        if (n->vmId == vmId) count++;
    }
    if (count == 0u) return 0u;

    ChAtomicReadyItem *dst = stackOut;
    if (count > stackCap) {
        dst = (ChAtomicReadyItem *)malloc(count * sizeof(ChAtomicReadyItem));
        if (dst == NULL) return 0u;
        *outHeap = dst;
    }

    size_t idx = 0u;
    ChAtomicReadyNode *prev = NULL;
    ChAtomicReadyNode *cur = g_ready_head;
    while (cur != NULL) {
        ChAtomicReadyNode *next = cur->next;
        if (cur->vmId == vmId) {
            if (prev != NULL) prev->next = next;
            else g_ready_head = next;
            if (next == NULL) g_ready_tail = prev;
            dst[idx].waiterId = cur->waiterId;
            dst[idx].outcome = cur->outcome;
            dst[idx].pad = 0u;
            idx++;
            free(cur);
        } else {
            prev = cur;
        }
        cur = next;
    }
    return idx;
}

static inline int ch_atomic_compute_deadline(double timeoutMs, uint64_t *outDeadline) {
    if (!isfinite(timeoutMs)) return 0;
    const uint64_t now = ch_monotonic_ns();
    double clamped = timeoutMs;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 1e11) clamped = 1e11;
    const uint64_t deltaNs = (uint64_t)ceil(clamped * 1000000.0);
    *outDeadline = now + deltaNs;
    return 1;
}

static inline int64_t ch_atomic_load_waitable(const void *ptr, int isBigInt64) {
    return isBigInt64 ? (int64_t)ch_atomic_load_u64(ptr) : (int64_t)(int32_t)ch_atomic_load_u32(ptr);
}

static void ch_expire_async_locked(int filterByLoc, uintptr_t bufAddr, size_t byteOffset, uint32_t filterVmId, int hasVmFilter, uint64_t nowNs) {
    ChAtomicWaiter *cur = g_wait_head;
    while (cur != NULL) {
        ChAtomicWaiter *next = cur->next;
        if (cur->isAsync && cur->hasDeadline && nowNs >= cur->deadlineNs) {
            const int matchLoc = !filterByLoc || (cur->bufAddr == bufAddr && cur->byteOffset == byteOffset);
            const int matchVm = !hasVmFilter || (cur->vmId == filterVmId);
            if (matchLoc && matchVm) {
                ch_waiter_unlink(cur);
                ch_ready_push(cur->vmId, cur->waiterId, CH_ATOMIC_WAIT_TIMED_OUT);
                free(cur);
            }
        }
        cur = next;
    }
}

ChAtomicWaitOutcome ch_atomics_wait_sync(
    uint32_t vmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    void *ptr,
    int isBigInt64,
    int64_t expected64,
    double timeoutMs
) {
    ch_atomic_reg_lock();
    if (ch_atomic_load_waitable(ptr, isBigInt64) != expected64) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_NOT_EQUAL;
    }
    if (timeoutMs == 0.0) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_TIMED_OUT;
    }

    ChCondition *cond = ch_condition_create();
    if (cond == NULL) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_TIMED_OUT;
    }

    ChAtomicWaiter waiter;
    memset(&waiter, 0, sizeof(waiter));
    waiter.bufAddr = bufAddr;
    waiter.byteOffset = byteOffset;
    waiter.vmId = vmId;
    waiter.isAsync = 0u;
    waiter.hasDeadline = (uint8_t)ch_atomic_compute_deadline(timeoutMs, &waiter.deadlineNs);
    waiter.cond = cond;
    ch_waiter_link(&waiter);

    /* Lock order: g_atomic_lock -> waiter.cond, so notify cannot signal before cond_wait starts. */
    ch_condition_lock(cond);
    ch_atomic_reg_unlock();

    while (!waiter.notified && !waiter.aborted) {
        if (waiter.hasDeadline) {
            const uint64_t now = ch_monotonic_ns();
            if (now >= waiter.deadlineNs) break;
            (void)ch_condition_wait(cond, waiter.deadlineNs - now);
        } else {
            (void)ch_condition_wait(cond, UINT64_MAX);
        }
    }
    const uint8_t wokeNotified = waiter.notified;
    const uint8_t wokeAborted = waiter.aborted;
    ch_condition_unlock(cond);

    if (wokeNotified) {
        ch_condition_destroy(cond);
        return CH_ATOMIC_WAIT_OK;
    }
    if (wokeAborted) {
        ch_condition_destroy(cond);
        return CH_ATOMIC_WAIT_TIMED_OUT;
    }

    /* Timed out: re-check under g_atomic_lock in case notify or abort raced with timeout. */
    ch_atomic_reg_lock();
    const uint8_t finalNotified = waiter.notified;
    const uint8_t finalAborted = waiter.aborted;
    if (!finalNotified && !finalAborted) {
        ch_waiter_unlink(&waiter);
    }
    ch_atomic_reg_unlock();
    ch_condition_destroy(cond);
    return finalNotified ? CH_ATOMIC_WAIT_OK : CH_ATOMIC_WAIT_TIMED_OUT;
}

ChAtomicWaitOutcome ch_atomics_register_async(
    uint32_t vmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    void *ptr,
    int isBigInt64,
    int64_t expected64,
    double timeoutMs,
    uint64_t *outWaiterId
) {
    ch_atomic_reg_lock();
    if (ch_atomic_load_waitable(ptr, isBigInt64) != expected64) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_NOT_EQUAL;
    }
    if (timeoutMs == 0.0) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_TIMED_OUT;
    }
    ChAtomicWaiter *waiter = (ChAtomicWaiter *)calloc(1u, sizeof(ChAtomicWaiter));
    if (waiter == NULL) {
        ch_atomic_reg_unlock();
        return CH_ATOMIC_WAIT_TIMED_OUT;
    }
    const uint64_t wid = g_next_waiter_id++;
    waiter->bufAddr = bufAddr;
    waiter->byteOffset = byteOffset;
    waiter->vmId = vmId;
    waiter->isAsync = 1u;
    waiter->hasDeadline = (uint8_t)ch_atomic_compute_deadline(timeoutMs, &waiter->deadlineNs);
    waiter->waiterId = wid;
    ch_waiter_link(waiter);
    ch_atomic_reg_unlock();
    if (outWaiterId != NULL) *outWaiterId = wid;
    return CH_ATOMIC_WAIT_OK;
}

size_t ch_atomics_notify(
    uint32_t callingVmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    uint64_t maxWake,
    ChAtomicReadyItem *stackOut,
    size_t stackCap,
    ChAtomicReadyItem **outHeap,
    size_t *outReadyCount
) {
    ch_atomic_reg_lock();
    const uint64_t nowNs = ch_monotonic_ns();
    ch_expire_async_locked(1, bufAddr, byteOffset, 0u, 0, nowNs);

    size_t woken = 0u;
    if (maxWake > 0u) {
        ChAtomicWaiter *cur = g_wait_head;
        while (cur != NULL && (uint64_t)woken < maxWake) {
            ChAtomicWaiter *next = cur->next;
            if (cur->bufAddr == bufAddr && cur->byteOffset == byteOffset) {
                ch_waiter_unlink(cur);
                if (cur->isAsync) {
                    ch_ready_push(cur->vmId, cur->waiterId, CH_ATOMIC_WAIT_OK);
                    free(cur);
                } else {
                    ch_condition_lock(cur->cond);
                    cur->notified = 1u;
                    ch_condition_signal(cur->cond);
                    ch_condition_unlock(cur->cond);
                }
                woken++;
            }
            cur = next;
        }
    }

    *outReadyCount = ch_ready_drain_vm_locked(callingVmId, stackOut, stackCap, outHeap);
    ch_atomic_reg_unlock();
    return woken;
}

size_t ch_atomics_poll_async(
    uint32_t vmId,
    ChAtomicReadyItem *stackOut,
    size_t stackCap,
    ChAtomicReadyItem **outHeap,
    int *outHasPending
) {
    ch_atomic_reg_lock();
    const uint64_t nowNs = ch_monotonic_ns();
    ch_expire_async_locked(0, 0u, 0u, vmId, 1, nowNs);
    const size_t readyCount = ch_ready_drain_vm_locked(vmId, stackOut, stackCap, outHeap);
    int hasPending = 0;
    for (ChAtomicWaiter *w = g_wait_head; w != NULL; w = w->next) {
        if (w->isAsync && w->vmId == vmId) {
            hasPending = 1;
            break;
        }
    }
    ch_atomic_reg_unlock();
    if (outHasPending != NULL) *outHasPending = hasPending;
    return readyCount;
}

int ch_atomics_has_pending_async(uint32_t vmId) {
    ch_atomic_reg_lock();
    int found = 0;
    for (ChAtomicWaiter *w = g_wait_head; w != NULL; w = w->next) {
        if (w->isAsync && w->vmId == vmId) { found = 1; break; }
    }
    if (!found) {
        for (ChAtomicReadyNode *n = g_ready_head; n != NULL; n = n->next) {
            if (n->vmId == vmId) { found = 1; break; }
        }
    }
    ch_atomic_reg_unlock();
    return found;
}

void ch_atomics_abort_sync_waiters(uint32_t vmId) {
    ch_atomic_reg_lock();
    ChAtomicWaiter *cur = g_wait_head;
    while (cur != NULL) {
        ChAtomicWaiter *next = cur->next;
        if (!cur->isAsync && cur->vmId == vmId) {
            ch_waiter_unlink(cur);
            ch_condition_lock(cur->cond);
            cur->aborted = 1u;
            ch_condition_signal(cur->cond);
            ch_condition_unlock(cur->cond);
        }
        cur = next;
    }
    ch_atomic_reg_unlock();
}

void ch_atomics_cleanup_vm(uint32_t vmId) {
    ch_atomic_reg_lock();
    ChAtomicWaiter *cur = g_wait_head;
    while (cur != NULL) {
        ChAtomicWaiter *next = cur->next;
        if (cur->vmId == vmId) {
            ch_waiter_unlink(cur);
            if (cur->isAsync) {
                free(cur);
            } else {
                ch_condition_lock(cur->cond);
                cur->aborted = 1u;
                ch_condition_signal(cur->cond);
                ch_condition_unlock(cur->cond);
            }
        }
        cur = next;
    }
    ChAtomicReadyNode *prev = NULL;
    ChAtomicReadyNode *rn = g_ready_head;
    while (rn != NULL) {
        ChAtomicReadyNode *next = rn->next;
        if (rn->vmId == vmId) {
            if (prev != NULL) prev->next = next;
            else g_ready_head = next;
            if (next == NULL) g_ready_tail = prev;
            free(rn);
        } else {
            prev = rn;
        }
        rn = next;
    }
    ch_atomic_reg_unlock();
}
