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

/* `obj.name` and `obj.name = val` (or a definition of the property) of plain objects, for a function that has no inline
 * caches. ch_shape_get_prop_cold returns what ch_get_prop_uncached returns. */
int ch_shape_get_prop_cold(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, uint64_t *outVal);
int ch_shape_set_prop_cold(ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine);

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

#ifdef __cplusplus
}
#endif

#endif
