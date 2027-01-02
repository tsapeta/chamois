/*
 * Native C11 Promise cell, slot, and fast-path primitives shared across Swift and Dispatch.c.
 */
#ifndef CHAMOIS_PROMISES_H
#define CHAMOIS_PROMISES_H

#include "DispatchABI.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Reads inline slot `slot` of plain object `objRaw` if its shape matches `expectedShape`.
 * Returns 1 and writes *outVal on hit, 0 on mismatch. */
int32_t ch_promise_read_slot(
    const ChVmState *vm,
    uint64_t objRaw,
    uint32_t expectedShape,
    uint32_t slot,
    uint64_t *outVal
);

/* Writes inline slot `slot` of plain object `objRaw` if its shape matches `expectedShape`
 * and `val` can be packed without triggering GC. Applies write barrier.
 * Returns 1 on success, 0 if shape mismatches or nursery is full for double boxing. */
int32_t ch_promise_write_slot_fast(
    ChVmState *vm,
    uint64_t objRaw,
    uint32_t expectedShape,
    uint32_t slot,
    uint64_t val
);

/* Reads raw SmallValue at `slot` (inline or overflow) of plain object at `objOff`. */
int32_t ch_promise_read_obj_slot_raw(
    const ChVmState *vm,
    uint32_t objOff,
    uint32_t slot,
    uint32_t *outSv
);

/* Returns 1 when `val` is a native Promise object (either exact `promiseShapeId` or has `stateAtom`). */
int32_t ch_promise_is_native(
    const ChVmState *vm,
    uint64_t val,
    uint32_t promiseShapeId,
    uint32_t stateAtom
);

/* Nursery-allocates a Promise object with shape `promiseShapeId`, prototype `protoOff`,
 * initial state (0=pending, 1=fulfilled, 2=rejected), and resultVal.
 * Returns 1 on success, 0 if nursery full or gcStress. */
int32_t ch_promise_alloc_fast(
    ChVmState *vm,
    uint32_t promiseShapeId,
    uint32_t protoOff,
    uint32_t state,
    uint64_t resultVal,
    uint64_t *outVal
);

/* Nursery-allocates a {promise, done=false} box with shape `boxShapeId` and `inlineCap` slots. */
int32_t ch_promise_alloc_box_fast(
    ChVmState *vm,
    uint32_t boxShapeId,
    uint16_t inlineCap,
    uint64_t promiseVal,
    uint64_t *outVal
);

/* Nursery-allocates a 4-slot reaction record {onF, onR, child, elemIndex} with shape `recShapeId`.
 * Pass `elemIndex < 0` when no combinator element index is stored (slot 3 = undefined). */
int32_t ch_promise_alloc_reaction_fast(
    ChVmState *vm,
    uint32_t recShapeId,
    uint64_t onF,
    uint64_t onR,
    uint64_t child,
    int32_t elemIndex,
    uint64_t *outVal
);

/* Returns 1 when `vm->absentCache` proves `val` has no `then` property. */
int32_t ch_promise_absent_then_hit(
    const ChVmState *vm,
    uint64_t val,
    uint32_t thenAtom
);

/* Interpreter / AOT fast path for extended Promise builtins (CH_NATIVE_FAST_PROMISE_EXT). */
int32_t ch_promise_ext_call_fast(
    ChVmState *vm,
    uint32_t subOp,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outVal
);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_PROMISES_H */
