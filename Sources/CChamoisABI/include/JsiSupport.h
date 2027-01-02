/*
 * Native C11 JSI support routines and generational WeakObject table.
 * Backing layer for ChamoisVM/JSIPrimitives.swift and ChamoisJSI/ChamoisJSIBridge.swift.
 */
#ifndef CHAMOIS_JSI_SUPPORT_H
#define CHAMOIS_JSI_SUPPORT_H

#include "DispatchABI.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- Generational WeakObject Table ---- */

uint64_t ch_weak_obj_alloc(ChVmState *vm, uint64_t objRaw);
uint64_t ch_weak_obj_lock(const ChVmState *vm, uint64_t packedHandle);
void ch_weak_obj_release(ChVmState *vm, uint64_t packedHandle);
uint32_t ch_weak_obj_active_count(const ChVmState *vm);
void ch_weak_obj_sweep(ChVmState *vm, const ChGcResolveInfo *info);
void ch_weak_obj_free(ChVmState *vm);

/* ---- JSI Cell, HostObject, HostFunction, and NativeState Inspection ---- */

int32_t ch_jsi_is_array(const ChVmState *vm, uint64_t val);
int32_t ch_jsi_is_function(const ChVmState *vm, uint64_t val);
int32_t ch_jsi_is_host_object(const ChVmState *vm, uint64_t val);
uint32_t ch_jsi_host_object_id(const ChVmState *vm, uint64_t val);
int32_t ch_jsi_is_host_function(const ChVmState *vm, uint64_t val);
uint32_t ch_jsi_host_function_id(const ChVmState *vm, uint64_t val);
int32_t ch_jsi_has_native_state(const ChVmState *vm, uint64_t val);
uint32_t ch_jsi_get_native_state_id(const ChVmState *vm, uint64_t val, uint32_t nsAtomId);

/* ---- JSI Shape & Enumerable Key Helpers ---- */

/* Looks up `atomId` in shared or dictionary shape `shapeId`.
 * Returns slot index (>= 0) or -1 if absent/invalid.
 * Sets *outFlags: bit 0 = writable, bit 1 = shape has lazy properties. */
int32_t ch_jsi_lookup_shape_slot(
    const ChVmState *vm,
    uint32_t shapeId,
    uint32_t atomId,
    uint8_t *outFlags
);

/* Collects ordered enumerable non-symbol/non-internal atom IDs of `shapeId`
 * (array indices ascending first, then string keys in insertion order).
 * Returns 1 on success (results in stackBuf or malloc'd *heapBuf), 0 if shape
 * has lazy properties (caller must fall back), or -1 on OOM. */
int32_t ch_jsi_read_shape_enum_keys(
    const ChVmState *vm,
    uint32_t shapeId,
    uint32_t *stackBuf,
    size_t stackCap,
    uint32_t **heapBuf,
    size_t *outCount
);

/* Fast path for JSI getPropertyNames on plain objects with null or default Object.prototype.
 * Allocates the result array and string keys directly in the C nursery.
 * Returns 1 on success, 0 to fall back to Swift. */
int32_t ch_jsi_get_property_names_fast(ChVmState *vm, uint64_t objRaw, uint64_t *outArrRaw);

/* ---- JSI Array & TypedArray Fast Paths ---- */

int32_t ch_jsi_alloc_array_fast(ChVmState *vm, uint32_t len, uint64_t *outArrRaw);
int32_t ch_jsi_array_size_fast(const ChVmState *vm, uint64_t arrRaw, size_t *outLen);
int32_t ch_jsi_array_push_many_fast(
    ChVmState *vm,
    uint64_t arrRaw,
    const uint64_t *elems,
    size_t count,
    size_t *outNewLen
);

/* Fast path for JSI Uint8Array(buffer, byteOffset, length).
 * Returns 1 on success, 0 to fall back to Swift (nursery full or gcStress),
 * -1 for TypeError (not an ArrayBuffer), -2 for RangeError (invalid offset/length). */
int32_t ch_jsi_alloc_uint8array_from_buffer_fast(
    ChVmState *vm,
    uint64_t abRaw,
    uint32_t byteOffset,
    uint32_t length,
    uint64_t *outTaRaw
);

/* ---- JSI Atom & Exception Summary Helpers ---- */

uint32_t ch_jsi_intern_atom_from_string(ChVmState *vm, uint64_t strRaw);
uint32_t ch_jsi_intern_atom_utf16(ChVmState *vm, const uint16_t *units, size_t len);

/* Zero-copy read of non-symbol atom bytes into *outPtr / *outLen.
 * Returns 1 for normal atoms, 0 for symbol atoms (caller resolves symbol description). */
int32_t ch_jsi_read_atom_utf8(
    const ChVmState *vm,
    uint32_t atomId,
    const uint8_t **outPtr,
    size_t *outLen
);

/* Formats a non-allocating exception summary into `buf` (not NUL-terminated; length in *outLen).
 * Returns 1 on success, 0 when caller should fall back to Swift (Symbol, non-SMI float,
 * closure constructor name lookup, or output larger than `cap`). */
int32_t ch_jsi_safe_exception_summary(
    const ChVmState *vm,
    uint64_t excRaw,
    uint32_t nameAtom,
    uint32_t msgAtom,
    char *buf,
    size_t cap,
    size_t *outLen
);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_JSI_SUPPORT_H */
