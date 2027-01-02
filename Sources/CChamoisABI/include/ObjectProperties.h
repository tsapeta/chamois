/*
 * The functions of `Object` and the operators that work with the properties of plain objects. They read the shared
 * shapes and the atoms (ShapeStore.h, AtomStore.h), so they need no cache that Swift fills.
 *
 * Each function returns 0 when Swift must do the operation, and then no object is different. No function runs script
 * code or a GC: a function that needs more memory than the nursery has returns 0.
 */
#ifndef CHAMOIS_OBJECT_PROPERTIES_H
#define CHAMOIS_OBJECT_PROPERTIES_H

#include "DispatchABI.h"
#include "ChamoisJSIBridge.h"

#ifdef __cplusplus
extern "C" {
#endif

// @ref LLP 0003#object-functions-in-c -- what these functions leave to Swift

/* The atom of a property key: a string, a symbol, or an integer. Returns 0 for other keys. Without `add`, a name that
 * has no atom gives CH_SHAPE_NONE: then no object has a property with this name. */
uint32_t ch_key_atom(ChVmState *vm, uint64_t key, int add);

/* `obj.name` for objects and functions of all kinds. Returns 1 with the value, or 3 with a getter that is a script
 * function. With `cached`, it returns 0 for a property that the Swift lookup puts in the caches of the VM. */
int ch_get_prop_uncached(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, int cached, uint64_t *outVal);

/* `obj[key]` for a string `key` and an `obj` for which ch_elem_key_atom returns 0. Returns what ch_get_prop_uncached returns. */
int ch_get_elem_uncached(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint64_t key, uint64_t *outVal);

/* `obj.name` and `obj.name = val` (or a definition of the property) of plain objects.
 * With `recordCache != 0`, populates megaGetCache / megaSetCache / absentCache and `ic` (when non-NULL)
 * using the same invariants as JSVM.swift. `ch_shape_get_prop_cold` and `ch_shape_set_prop_cold` pass
 * `ic = NULL, recordCache = 0` for cold functions without inline caches. */
int ch_plain_get_prop_cached(
    ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, ChPic4 *ic, int recordCache, uint64_t *outVal);
int ch_plain_set_prop_cached(
    ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine, ChPic4 *ic, int recordCache);
int ch_shape_get_prop_cold(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, uint64_t *outVal);
int ch_shape_set_prop_cold(ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine);

/* Lazy allocation of shared property caches owned by ChVmState (freed in JSVM.deinit). */
ChMegaGetEntry *ch_ensure_mega_get_cache(ChVmState *vm);
ChMegaSetEntry *ch_ensure_mega_set_cache(ChVmState *vm);
ChAbsentCacheEntry *ch_ensure_absent_cache(ChVmState *vm);
ChByValEntry *ch_ensure_byval_get(ChVmState *vm);
ChByValEntry *ch_ensure_byval_set(ChVmState *vm);

/* Populate the 2-way ByVal string-key caches and stamp ASCII inline string pad atoms in C. */
void ch_record_byval_get(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint32_t atom);
void ch_record_byval_set(ChVmState *vm, uint32_t oldShape, uint64_t objVal, uint64_t keyVal, uint32_t atom);

/* Prototype-holder tracking for the current picEpoch (shared by C and Swift PIC recording). */
void ch_mark_proto_chain_in_pic(ChVmState *vm, uint32_t protoOff);
int ch_is_proto_holder_in_pic(const ChVmState *vm, uint32_t off);
void ch_clear_proto_holders_in_pic(ChVmState *vm);
void ch_free_proto_holders_in_pic(ChVmState *vm);

/* `hasOwnProperty` and `in`. The functions for a miss in ownKeyCache add the answers to the cache. */
int ch_object_has_own_cold(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t *out);
int ch_object_has_property_cold(ChVmState *vm, uint64_t keyVal, uint64_t objVal, uint64_t *out);

static inline int ch_object_has_own(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t *out) {
    return ch_ownkey_has_own(vm, objVal, keyVal, out) || ch_object_has_own_cold(vm, objVal, keyVal, out);
}

static inline int ch_object_has_property(ChVmState *vm, uint64_t keyVal, uint64_t objVal, uint64_t *out) {
    return ch_ownkey_has_property(vm, keyVal, objVal, out) || ch_object_has_property_cold(vm, keyVal, objVal, out);
}

/* Object.defineProperty and Reflect.defineProperty for a property that the object does not have. */
int ch_object_define_property(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out, int isReflect);
int ch_object_get_own_property_descriptor(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out);
/* `__ch_priv_in(object, key)`, `#x in object` (see also ch_private_get in DispatchABI.h). */
int ch_private_in(const ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t *out);

/* Object.assign(target, sources...). When it returns 0, it can have copied the first sources: Swift copies them again,
 * and this has the same result, because no setter ran. */
int ch_object_assign(ChVmState *vm, uint64_t target, const uint64_t *sources, uint32_t count);
/* `__ch_obj_spread(target, source)`: `{ ...source }` for a new object `target`. It defines the properties, so no setter
 * runs and no prototype matters. */
int ch_object_spread(ChVmState *vm, uint64_t target, uint64_t source);

/* `__ch_obj_rest(source, excludedKeys)`. The function for a miss in objRestCache adds the copy to the cache. */
int ch_object_rest_cold(ChVmState *vm, uint64_t srcVal, uint64_t exclVal, uint64_t *out);

#if !defined(__swift__)
static inline int ch_object_rest(ChVmState *vm, uint64_t srcVal, uint64_t exclVal, uint64_t *out) {
    return ch_obj_rest_fast(vm, srcVal, exclVal, out) || ch_object_rest_cold(vm, srcVal, exclVal, out);
}
#endif

int ch_object_keys(ChVmState *vm, uint64_t obj, uint64_t *out);
int ch_object_values(ChVmState *vm, uint64_t obj, uint64_t *out);
int ch_object_entries(ChVmState *vm, uint64_t obj, uint64_t *out);
/* The keys of a `for...in` loop, after a miss in forInCache. The loops share the array, so it is frozen. */
int ch_object_for_in_keys_cold(ChVmState *vm, uint64_t obj, uint64_t *out);

/* 2-entry C UTF-16 decode cache on ChVmState (cleared on every GC and snapshot reset, freed in JSVM.deinit). */
void ch_utf16_cache_clear(ChVmState *vm);
void ch_utf16_cache_free(ChVmState *vm);
/* Looks up or decodes a string (>= 64 bytes) into the 2-entry cache. Returns 1 with (*outPtr, *outLen) on hit/fill,
 * or 0 for non-strings, strings < 64 bytes, or allocation failure. Pointer is valid until next GC or cache write. */
int ch_string_utf16_cached(ChVmState *vm, uint64_t strVal, const uint16_t **outPtr, uint32_t *outLen);
/* Non-ASCII (and general string) charCodeAt, charAt / s[i], and String.prototype.at in C using the 2-entry cache. */
int ch_string_char_code_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, uint64_t *outVal);
int ch_string_char_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, int exactIndexOnly, uint64_t *outVal);
int ch_string_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, uint64_t *outVal);

/* Single-shot C batch shape transition reading ChJsiPropSpec directly (avoids Swift temp copy). */
uint32_t ch_shape_add_batch_jsi(
    ChShapeStore *store,
    uint32_t startShape,
    uint16_t inlineCap,
    const ChJsiPropSpec *specs,
    uint32_t specCount,
    uint32_t *outFirstSlot
);

/* Zero-GC pure-C fast paths for pure-value JSI createObjectWithProperties and defineProperties. */
int ch_jsi_create_object_with_values(
    ChVmState *vm,
    uint64_t protoRaw,
    const ChJsiPropSpec *specs,
    uint32_t count,
    uint64_t *outObj
);
int ch_jsi_define_value_properties(
    ChVmState *vm,
    uint64_t objRaw,
    const ChJsiPropSpec *specs,
    uint32_t count
);

#ifdef __cplusplus
}
#endif

#endif
