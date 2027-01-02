/*
 * Native C11 Promise cell, slot, and fast-path primitives.
 * See include/Promises.h.
 */

#include "include/Promises.h"
#include "include/ShapeStore.h"

#include <string.h>

int32_t ch_promise_read_slot(
    const ChVmState *vm,
    uint64_t objRaw,
    uint32_t expectedShape,
    uint32_t slot,
    uint64_t *outVal
) {
    if (!ch_is_object(objRaw)) return 0;
    const uint32_t off = ch_as_ptr(objRaw);
    if (off == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || hdr.extra != expectedShape || slot >= (uint32_t)hdr.aux) {
        return 0;
    }
    uint32_t sv = 0u;
    memcpy(&sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4u);
    *outVal = ch_unpack_sv(cage, sv);
    return 1;
}

int32_t ch_promise_write_slot_fast(
    ChVmState *vm,
    uint64_t objRaw,
    uint32_t expectedShape,
    uint32_t slot,
    uint64_t val
) {
    if (!ch_is_object(objRaw)) return 0;
    const uint32_t off = ch_as_ptr(objRaw);
    if (off == 0u) return 0;
    uint8_t *cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || hdr.extra != expectedShape || slot >= (uint32_t)hdr.aux) {
        return 0;
    }
    uint32_t sv = 0u;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
    memcpy(cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4u);
    ch_check_write_barrier(vm, off, sv);
    return 1;
}

int32_t ch_promise_read_obj_slot_raw(
    const ChVmState *vm,
    uint32_t objOff,
    uint32_t slot,
    uint32_t *outSv
) {
    if (objOff == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + objOff, sizeof(oc));
    if (slot < (uint32_t)oc.header.aux) {
        memcpy(outSv, cage + objOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4u);
        return 1;
    }
    if (oc.overflow == 0u) return 0;
    ChSmallValueArrayCell ovf;
    memcpy(&ovf, cage + oc.overflow, sizeof(ovf));
    const uint32_t oi = slot - (uint32_t)oc.header.aux;
    if (oi >= ovf.len) return 0;
    memcpy(outSv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)oi * 4u, 4u);
    return 1;
}

int32_t ch_promise_is_native(
    const ChVmState *vm,
    uint64_t val,
    uint32_t promiseShapeId,
    uint32_t stateAtom
) {
    if (!ch_is_object(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT) return 0;
    if (hdr.extra == promiseShapeId) return 1;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    return ch_shape_find_any(vm->shapeStore, hdr.extra, stateAtom, &slot, &attrs) ? 1 : 0;
}

int32_t ch_promise_alloc_fast(
    ChVmState *vm,
    uint32_t promiseShapeId,
    uint32_t protoOff,
    uint32_t state,
    uint64_t resultVal,
    uint64_t *outVal
) {
    if (vm->gcStress != 0u || promiseShapeId == 0u) return 0;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    uint32_t resSv = CH_SV_UNDEFINED;
    const uint32_t needBox = ch_try_pack_sv_noalloc(resultVal, &resSv) ? 0u : 16u;
    const uint32_t off = vm->nurseryPtr;
    if ((uint64_t)size + (uint64_t)needBox > (uint64_t)(vm->nurseryEnd - off)) return 0;
    vm->nurseryPtr = off + size;
    if (needBox != 0u && !ch_try_pack_sv_fast(vm, resultVal, &resSv)) {
        vm->nurseryPtr = off;
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    const ChObjectCell oc = {
        { CH_CELL_OBJECT, vm->allocFlags, 4u, promiseShapeId },
        0u,
        protoOff
    };
    const uint32_t slots[4] = {
        (state << 3) | CH_STAG_SMI,
        resSv,
        CH_SV_UNDEFINED,
        CH_SV_UNDEFINED
    };
    memcpy(cage + off, &oc, sizeof(oc));
    memcpy(cage + off + sizeof(oc), slots, sizeof(slots));
    ch_check_write_barrier(vm, off, resSv);
    *outVal = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

int32_t ch_promise_alloc_box_fast(
    ChVmState *vm,
    uint32_t boxShapeId,
    uint16_t inlineCap,
    uint64_t promiseVal,
    uint64_t *outVal
) {
    if (vm->gcStress != 0u || boxShapeId == 0u || inlineCap < 2u) return 0;
    uint32_t pSv = CH_SV_UNDEFINED;
    if (!ch_try_pack_sv_noalloc(promiseVal, &pSv)) return 0;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + (size_t)inlineCap * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (size > vm->nurseryEnd - off) return 0;
    vm->nurseryPtr = off + size;
    uint8_t *cage = vm->cageBase;
    const ChObjectCell oc = {
        { CH_CELL_OBJECT, vm->allocFlags, inlineCap, boxShapeId },
        0u,
        0u
    };
    memcpy(cage + off, &oc, sizeof(oc));
    uint8_t *slotBase = cage + off + sizeof(oc);
    memcpy(slotBase, &pSv, 4u);
    const uint32_t fSv = CH_SV_FALSE;
    memcpy(slotBase + 4u, &fSv, 4u);
    const uint32_t uSv = CH_SV_UNDEFINED;
    for (uint16_t i = 2u; i < inlineCap; i++) {
        memcpy(slotBase + (size_t)i * 4u, &uSv, 4u);
    }
    ch_check_write_barrier(vm, off, pSv);
    *outVal = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

int32_t ch_promise_alloc_reaction_fast(
    ChVmState *vm,
    uint32_t recShapeId,
    uint64_t onF,
    uint64_t onR,
    uint64_t child,
    int32_t elemIndex,
    uint64_t *outVal
) {
    if (vm->gcStress != 0u || recShapeId == 0u) return 0;
    uint32_t svF = CH_SV_UNDEFINED;
    uint32_t svR = CH_SV_UNDEFINED;
    uint32_t svC = CH_SV_UNDEFINED;
    uint32_t needBox = 0u;
    if (!ch_try_pack_sv_noalloc(onF, &svF)) needBox += 16u;
    if (!ch_try_pack_sv_noalloc(onR, &svR)) needBox += 16u;
    if (!ch_try_pack_sv_noalloc(child, &svC)) needBox += 16u;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + 4u * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if ((uint64_t)size + (uint64_t)needBox > (uint64_t)(vm->nurseryEnd - off)) return 0;
    vm->nurseryPtr = off + size;
    if (needBox != 0u) {
        if (!ch_try_pack_sv_fast(vm, onF, &svF) ||
            !ch_try_pack_sv_fast(vm, onR, &svR) ||
            !ch_try_pack_sv_fast(vm, child, &svC)) {
            vm->nurseryPtr = off;
            return 0;
        }
    }
    uint8_t *cage = vm->cageBase;
    const ChObjectCell oc = {
        { CH_CELL_OBJECT, vm->allocFlags, 4u, recShapeId },
        0u,
        0u
    };
    const uint32_t slot3 = elemIndex >= 0
        ? (((uint32_t)elemIndex << 3) | CH_STAG_SMI)
        : CH_SV_UNDEFINED;
    const uint32_t slots[4] = { svF, svR, svC, slot3 };
    memcpy(cage + off, &oc, sizeof(oc));
    memcpy(cage + off + sizeof(oc), slots, sizeof(slots));
    ch_check_write_barrier(vm, off, svF);
    ch_check_write_barrier(vm, off, svR);
    ch_check_write_barrier(vm, off, svC);
    *outVal = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

int32_t ch_promise_absent_then_hit(
    const ChVmState *vm,
    uint64_t val,
    uint32_t thenAtom
) {
    if (!ch_is_object(val) || vm->absentCache == NULL) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT ||
        (oc.header.flags & (CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) != 0u ||
        oc.proto == 0u) {
        return 0;
    }
    const uint32_t idx = (((oc.header.extra * 2654435761u) ^ (thenAtom * 2246822519u)) >> 23) & (CH_ABSENT_CACHE_SIZE - 1u);
    const ChAbsentCacheEntry e = vm->absentCache[idx];
    if (e.shapeId == oc.header.extra && e.atomId == thenAtom && e.protoOff == oc.proto && e.epoch == vm->picEpoch) {
        ChObjectCell po;
        memcpy(&po, cage + oc.proto, sizeof(po));
        if (po.header.kind == CH_CELL_OBJECT && po.header.extra == e.protoShape) {
            return 1;
        }
    }
    return 0;
}

int32_t ch_promise_ext_call_fast(
    ChVmState *vm,
    uint32_t subOp,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *outVal
) {
    if (subOp != CH_PROMISE_EXT_REJECT) return 0;
    if (vm->gcStress != 0u || vm->promiseCtor == 0u || thisVal != vm->promiseCtor ||
        vm->promiseShapeId == 0u || vm->promiseProto == 0u) {
        return 0;
    }
    const int isTracked = vm->promiseRejectionHooks != 0u;
    if (isTracked && (vm->promiseRejectionHooks != CH_REJECTIONS_LIST || vm->rejectedCount >= vm->rejectedCap)) {
        return 0;
    }
    const uint64_t reason = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
    uint64_t pVal = CH_ETAG_UNDEFINED;
    if (!ch_promise_alloc_fast(vm, vm->promiseShapeId, vm->promiseProto, 2u, reason, &pVal)) {
        return 0;
    }
    if (isTracked) {
        const uint32_t pOff = ch_as_ptr(pVal);
        const uint32_t mark = CH_SV_TRUE;
        memcpy(vm->cageBase + pOff + sizeof(ChObjectCell) + 8u, &mark, 4u);
        vm->rejectedPromises[vm->rejectedCount++] = pVal;
    }
    *outVal = pVal;
    return 1;
}
