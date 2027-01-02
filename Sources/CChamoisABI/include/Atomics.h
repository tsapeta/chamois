/*
 * Native C11 ECMAScript Atomics operations, validation, interpreter/AOT fast paths,
 * and cross-VM FIFO wait/notify registry (Atomics.h / Atomics.c).
 */
#ifndef CHAMOIS_ATOMICS_H
#define CHAMOIS_ATOMICS_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Sub-opcodes carried in the upper byte of CH_NATIVE_FAST_ATOMICS. */
typedef enum {
    CH_ATOMICS_OP_ADD = 0,
    CH_ATOMICS_OP_SUB = 1,
    CH_ATOMICS_OP_AND = 2,
    CH_ATOMICS_OP_OR = 3,
    CH_ATOMICS_OP_XOR = 4,
    CH_ATOMICS_OP_EXCHANGE = 5,
    CH_ATOMICS_OP_COMPARE_EXCHANGE = 6,
    CH_ATOMICS_OP_LOAD = 7,
    CH_ATOMICS_OP_STORE = 8,
    CH_ATOMICS_OP_IS_LOCK_FREE = 9,
    CH_ATOMICS_OP_PAUSE = 10
} ChAtomicsFastOp;

typedef enum {
    CH_ATOMIC_ERR_OK = 0,
    CH_ATOMIC_ERR_NOT_TA = 1,
    CH_ATOMIC_ERR_NOT_INT_TA = 2,
    CH_ATOMIC_ERR_NO_BUFFER = 3,
    CH_ATOMIC_ERR_NOT_SHARED = 4,
    CH_ATOMIC_ERR_IMMUTABLE = 5,
    CH_ATOMIC_ERR_DETACHED = 6,
    CH_ATOMIC_ERR_OOB = 7
} ChAtomicsValidateStatus;

typedef struct {
    uint32_t kind;
    uint32_t elemSize;
    uint32_t liveLen;
    uint32_t isShared;
} ChAtomicTaInfo;

typedef struct {
    void *ptr;
    uintptr_t baseAddr;
    size_t byteOffset;
} ChAtomicElemLoc;

/* Validates ValidateIntegerTypedArray(val, waitable, requireShared, forWrite). */
ChAtomicsValidateStatus ch_atomics_validate_ta(
    const uint8_t *cage,
    uint64_t val,
    int waitable,
    int requireShared,
    int forWrite,
    ChAtomicTaInfo *outInfo
);

/* Re-resolves live element pointer after user JS coercions. Returns 1 on success, 0 if detached/OOB. */
int ch_atomics_resolve_ptr(
    const uint8_t *cage,
    uint64_t taVal,
    size_t index,
    uint32_t elemSize,
    ChAtomicElemLoc *outLoc
);

/* Size-dispatched seq-cst atomic primitives for Swift slow-path fallbacks. */
uint64_t ch_atomics_elem_load(const void *ptr, uint32_t elemSize);
void ch_atomics_elem_store(void *ptr, uint32_t elemSize, uint64_t val);
uint64_t ch_atomics_elem_rmw(void *ptr, uint32_t elemSize, int32_t op, uint64_t val);
uint64_t ch_atomics_elem_cmpxchg(void *ptr, uint32_t elemSize, uint64_t expected, uint64_t replacement);

/* Interpreter/AOT fast-path dispatcher for CH_NATIVE_FAST_ATOMICS (subOp in 0..10).
 * Returns 1 with *out populated, or 0 to fall back to Swift. */
int ch_atomics_call_fast(
    ChVmState *vm,
    uint32_t subOp,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
);

/* ---- Cross-VM FIFO Wait / Notify Registry ---- */

typedef enum {
    CH_ATOMIC_WAIT_OK = 0,
    CH_ATOMIC_WAIT_NOT_EQUAL = 1,
    CH_ATOMIC_WAIT_TIMED_OUT = 2
} ChAtomicWaitOutcome;

typedef struct {
    uint64_t waiterId;
    uint32_t outcome; /* CH_ATOMIC_WAIT_OK or CH_ATOMIC_WAIT_TIMED_OUT */
    uint32_t pad;
} ChAtomicReadyItem;

ChAtomicWaitOutcome ch_atomics_wait_sync(
    uint32_t vmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    void *ptr,
    int isBigInt64,
    int64_t expected64,
    double timeoutMs
);

/* Returns CH_ATOMIC_WAIT_OK (enqueued with *outWaiterId), NOT_EQUAL, or TIMED_OUT. */
ChAtomicWaitOutcome ch_atomics_register_async(
    uint32_t vmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    void *ptr,
    int isBigInt64,
    int64_t expected64,
    double timeoutMs,
    uint64_t *outWaiterId
);

/* Wakes up to maxWake waiters at (bufAddr, byteOffset).
 * Ready async items belonging to callingVmId are written to stackOut or malloc'd *outHeap (caller frees). */
size_t ch_atomics_notify(
    uint32_t callingVmId,
    uintptr_t bufAddr,
    size_t byteOffset,
    uint64_t maxWake,
    ChAtomicReadyItem *stackOut,
    size_t stackCap,
    ChAtomicReadyItem **outHeap,
    size_t *outReadyCount
);

/* Expires timed-out async waiters for vmId and drains ready items for vmId. */
size_t ch_atomics_poll_async(
    uint32_t vmId,
    ChAtomicReadyItem *stackOut,
    size_t stackCap,
    ChAtomicReadyItem **outHeap,
    int *outHasPending
);

int ch_atomics_has_pending_async(uint32_t vmId);
void ch_atomics_abort_sync_waiters(uint32_t vmId);
void ch_atomics_cleanup_vm(uint32_t vmId);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_ATOMICS_H */
