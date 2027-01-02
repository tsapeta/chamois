/*
 * The functions of `Object` and the operators that work with the properties of plain objects.
 * See include/ObjectProperties.h.
 *
 * A plain object here is a CH_CELL_OBJECT cell with a shared shape: not an `arguments` object, not the object of a
 * primitive value, without lazy properties, and without a dictionary shape. The shape has the names, the attributes,
 * and the slots of its properties, so each function first looks at all shapes and values that it needs, and only then
 * allocates and writes. No function runs a GC, so cage offsets stay valid in a function. A pointer to a shape stays
 * valid too, but a pointer to property entries does not after an add of a property to any shape.
 */
// @ref LLP 0003#object-functions-in-c -- what these functions leave to Swift

#include "include/ObjectProperties.h"
#include "include/AtomStore.h"
#include "include/ChamoisPlatform.h"
#include "include/ShapeStore.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- Names ---- */

#define CH_NAME_PLAIN    0u
#define CH_NAME_INDEX    1u /* an array index, which comes before the other names in the order of the keys */
#define CH_NAME_SYMBOL   2u
#define CH_NAME_INTERNAL 3u /* a private name or an internal slot */
#define CH_NAME_HELPER   4u /* `__ch_...`: a function of the compiler. Only global objects have them. */
#define CH_NAME_PROTO    5u /* `__proto__` */

/* The number that the name is, or UINT32_MAX when it is not an array index. */
static uint32_t ch_name_index(const uint8_t *name, uint32_t len) {
    if (len == 0u || len > 10u || name[0] < '0' || name[0] > '9' || (name[0] == '0' && len > 1u)) return UINT32_MAX;
    uint64_t value = 0;
    for (uint32_t i = 0; i < len; i++) {
        if (name[i] < '0' || name[i] > '9') return UINT32_MAX;
        value = value * 10u + (uint64_t)(name[i] - '0');
    }
    return value < UINT32_MAX ? (uint32_t)value : UINT32_MAX;
}

static uint32_t ch_name_kind(const ChAtomStore *atoms, uint32_t atom) {
    const ChAtomMeta *m = &atoms->metas[atom];
    const uint32_t len = CH_ATOM_LEN(m);
    if (len == 0u) return CH_NAME_PLAIN;
    const uint8_t *name = atoms->bytes + m->off;
    switch (name[0]) {
    case 0xEE:
        if (len < 3u || name[1] != 0x80 || name[2] > 0x82) return CH_NAME_PLAIN;
        return name[2] == 0x80 ? CH_NAME_SYMBOL : CH_NAME_INTERNAL;
    case '_':
        if (len >= 5u && memcmp(name, "__ch_", 5) == 0) return CH_NAME_HELPER;
        return len == 9u && memcmp(name, "__proto__", 9) == 0 ? CH_NAME_PROTO : CH_NAME_PLAIN;
    default:
        return name[0] >= '0' && name[0] <= '9' && ch_name_index(name, len) != UINT32_MAX ? CH_NAME_INDEX : CH_NAME_PLAIN;
    }
}

/* A lone surrogate in WTF-8 starts with 0xED and a byte from 0xA0. */
static int ch_has_surrogate(const uint8_t *bytes, uint32_t len) {
    const uint8_t *p = bytes, *const end = bytes + len;
    while (p < end && (p = (const uint8_t *)memchr(p, 0xED, (size_t)(end - p))) != NULL) {
        if (p + 1 < end && p[1] >= 0xA0) return 1;
        p++;
    }
    return 0;
}

static uint32_t ch_name_atom(ChVmState *vm, const uint8_t *bytes, uint32_t len, int add) {
    if (add) return ch_atom_intern(vm->atomStore, bytes, len);
    const uint32_t atom = ch_atom_find(vm->atomStore, bytes, len);
    return atom == 0u ? CH_SHAPE_NONE : atom;
}

uint32_t ch_key_atom(ChVmState *vm, uint64_t key, int add) {
    uint8_t *const cage = vm->cageBase;
    if (ch_is_string(key)) {
        const uint32_t off = ch_as_ptr(key);
        if (off == 0u) return 0u;
        ChStringInlineCell cell;
        memcpy(&cell, cage + off, sizeof(cell));
        const uint32_t len = cell.header.extra;
        const int isAscii = (cell.header.flags & CH_FLAG_ASCII) != 0u;
        const uint8_t *bytes = cage + off + sizeof(ChStringInlineCell);
        const int keepsAtom = cell.header.kind == CH_CELL_STRING_INLINE && isAscii && len > 0u;
        if (keepsAtom && cell.pad != 0u) return cell.pad;
        if (cell.header.kind == CH_CELL_STRING_EXT) {
            memcpy(&bytes, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(bytes));
            if (bytes == NULL) return 0u;
        } else if (cell.header.kind != CH_CELL_STRING_INLINE) {
            return 0u;
        }
        if (!isAscii && ch_has_surrogate(bytes, len)) return 0u;
        const uint32_t atom = ch_name_atom(vm, bytes, len, add);
        if (keepsAtom && atom != CH_SHAPE_NONE) memcpy(cage + off + offsetof(ChStringInlineCell, pad), &atom, 4);
        return atom;
    }
    if (ch_is_cell(key)) {
        const uint32_t off = ch_as_ptr(key);
        if (off == 0u || cage[off] != CH_CELL_SYMBOL) return 0u;
        uint32_t atom;
        memcpy(&atom, cage + off + offsetof(ChSymbolCell, atomId), 4);
        return atom;
    }
    if (!ch_is_number(key)) return 0u;
    const double d = ch_u64_to_f64(key);
    if (!(d >= -2147483648.0 && d <= 2147483647.0)) return 0u;
    const int32_t i = (int32_t)d;
    if ((double)i != d) return 0u;
    if (vm->intAtomCache != NULL) {
        const ChIntAtomEntry *e = &vm->intAtomCache[(uint32_t)i & (CH_INT_ATOM_CACHE_SIZE - 1u)];
        if (e->atom != 0u && e->key == i) return e->atom;
    }
    char text[12];
    const int len = snprintf(text, sizeof(text), "%d", (int)i);
    return ch_name_atom(vm, (const uint8_t *)text, (uint32_t)len, add);
}

/* ---- Plain objects ---- */

typedef struct {
    ChObjectCell cell;
    const ChShapeDesc *shape;
    uint32_t off;
    uint32_t overflowLen;
} ChPlainObject;

static inline int ch_plain_object_at(const ChVmState *vm, uint32_t off, ChPlainObject *o) {
    const uint8_t *const cage = vm->cageBase;
    if (off == 0u) return 0;
    memcpy(&o->cell, cage + off, sizeof(o->cell));
    if (o->cell.header.kind != CH_CELL_OBJECT || (o->cell.header.flags & CH_FLAG_ARGUMENTS) != 0u) return 0;
    o->shape = ch_shape_desc(vm->shapeStore, o->cell.header.extra);
    if (o->shape == NULL || o->shape->special != 0u) return 0;
    o->off = off;
    o->overflowLen = 0u;
    if (o->cell.overflow != 0u) {
        memcpy(&o->overflowLen, cage + o->cell.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    }
    return 1;
}

static inline int ch_plain_object(const ChVmState *vm, uint64_t val, ChPlainObject *o) {
    return ch_is_object(val) && ch_plain_object_at(vm, ch_as_ptr(val), o);
}

/* Plain object with either a shared shape (o->shape != NULL, *outDict == NULL) or a dictionary
 * shape (o->shape == NULL, *outDict != NULL). Rejects arguments objects, symPrim wrappers, and
 * objects with pending lazy properties. */
static inline int ch_plain_or_dict_object_at(
    const ChVmState *vm, uint32_t off, ChPlainObject *o, const ChDictShape **outDict
) {
    const uint8_t *const cage = vm->cageBase;
    if (off == 0u) return 0;
    memcpy(&o->cell, cage + off, sizeof(o->cell));
    if (o->cell.header.kind != CH_CELL_OBJECT || (o->cell.header.flags & CH_FLAG_ARGUMENTS) != 0u) return 0;
    const uint32_t shapeId = o->cell.header.extra;
    o->shape = ch_shape_desc(vm->shapeStore, shapeId);
    if (__builtin_expect(o->shape != NULL, 1)) {
        if (o->shape->special != 0u) return 0;
        *outDict = NULL;
    } else {
        const ChDictShape *d = ch_shape_dict(vm->shapeStore, shapeId);
        if (d == NULL || d->special != 0u) return 0;
        *outDict = d;
    }
    o->off = off;
    o->overflowLen = 0u;
    if (o->cell.overflow != 0u) {
        memcpy(&o->overflowLen, cage + o->cell.overflow + offsetof(ChSmallValueArrayCell, len), 4);
    }
    return 1;
}

static inline int ch_plain_or_dict_object(
    const ChVmState *vm, uint64_t val, ChPlainObject *o, const ChDictShape **outDict
) {
    return ch_is_object(val) && ch_plain_or_dict_object_at(vm, ch_as_ptr(val), o, outDict);
}

static inline int ch_plain_or_dict_find(
    const ChVmState *vm, const ChPlainObject *o, const ChDictShape *dict, uint32_t atom,
    uint32_t *outSlot, uint8_t *outAttrs
) {
    if (__builtin_expect(dict == NULL, 1)) {
        const ChPropEntry *e = ch_shape_find(vm->shapeStore, o->shape, atom);
        if (e == NULL) return 0;
        *outSlot = e->slot;
        *outAttrs = e->attrs;
        return 1;
    }
    const ChDictEntry *de = ch_dict_find(dict, atom);
    if (de == NULL) return 0;
    *outSlot = de->slot;
    *outAttrs = de->attrs;
    return 1;
}

/* A plain object that can get new properties here: no cache knows the object as a prototype, and it is not one of the
 * objects with a state that depends on its properties. */
static int ch_open_object_at(const ChVmState *vm, uint32_t off, ChPlainObject *o) {
    return vm->padFast == 1u && ch_plain_object_at(vm, off, o) &&
           (o->cell.header.flags & (CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE | CH_FLAG_PROTO_HOLDER)) == 0u &&
           off != vm->globalObj && off != vm->objectProto && off != vm->arrayProto && off != vm->stringProto &&
           off != vm->regexpProto;
}

static inline uint32_t ch_plain_slot(const uint8_t *cage, const ChPlainObject *o, uint32_t slot) {
    uint32_t sv = CH_SV_UNDEFINED;
    const uint32_t inlineCap = o->cell.header.aux;
    if (slot < inlineCap) {
        memcpy(&sv, cage + o->off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
    } else if (slot - inlineCap < o->overflowLen) {
        memcpy(&sv, cage + o->cell.overflow + sizeof(ChSmallValueArrayCell) + (size_t)(slot - inlineCap) * 4u, 4);
    }
    return sv;
}

/* The kind of the object cell of a value, or 0xff. */
static inline uint8_t ch_sv_object_kind(const uint8_t *cage, uint32_t sv) {
    return (sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv & ~7u) != 0u ? cage[sv & ~7u] : 0xffu;
}

/* The slot has no value that a copy can take: it has a getter or a setter, or it is not initialized. */
static inline int ch_sv_is_special(const uint8_t *cage, uint32_t sv) {
    return sv == CH_SV_EMPTY || ch_sv_object_kind(cage, sv) == CH_CELL_ACCESSOR;
}

/* Lists with at most CH_SHORT_LIST values are copied and filled one value after the other. Clang makes calls of memcpy
 * and memset_pattern16 from such loops, and for the few properties of a usual object the calls take longer than the
 * loop. CH_KEEP_LOOP hides the value from this optimization. */
#define CH_SHORT_LIST   16u
#define CH_KEEP_LOOP(x) __asm__("" : "+r"(x))

/* Copies n values. Returns 0 when one of them is special, and then `to` has some of the values. Both arrays can be in
 * the cage, which has no fixed type, but they do not overlap. */
static inline __attribute__((always_inline)) int ch_copy_short_list(uint8_t *cage, uint32_t *restrict to, const uint32_t *restrict from, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        uint32_t sv = from[i];
        CH_KEEP_LOOP(sv);
        const uint32_t tag = sv & CH_STAG_MASK;
        if (tag == CH_STAG_OBJECT || tag == CH_STAG_BOXED_DOUBLE || sv == CH_SV_EMPTY) {
            if (ch_sv_is_special(cage, sv)) return 0;
            ch_unshare_boxed_double(cage, sv);
        }
        to[i] = sv;
    }
    return 1;
}

/* The same for lists of all lengths. */
static inline int ch_copy_values(uint8_t *cage, uint32_t *restrict to, const uint32_t *restrict from, uint32_t n) {
    if (n <= CH_SHORT_LIST) return ch_copy_short_list(cage, to, from, n);
    uint32_t other = 0u;
    for (uint32_t i = 0; i < n; i++) {
        const uint32_t sv = from[i], tag = sv & CH_STAG_MASK;
        to[i] = sv;
        other |= (uint32_t)(tag == CH_STAG_OBJECT) | (uint32_t)(tag == CH_STAG_BOXED_DOUBLE) | (uint32_t)(sv == CH_SV_EMPTY);
    }
    for (uint32_t i = 0; other != 0u && i < n; i++) {
        const uint32_t sv = to[i];
        if (ch_sv_is_special(cage, sv)) return 0;
        ch_unshare_boxed_double(cage, sv);
    }
    return 1;
}

/* Writes `undefined` to the slots start ..< end. */
static inline void ch_clear_slots(uint32_t *slots, uint32_t start, uint32_t end) {
    if (end - start <= CH_SHORT_LIST) {
        for (uint32_t i = start; i < end; i++) {
            uint32_t sv = CH_SV_UNDEFINED;
            CH_KEEP_LOOP(sv);
            slots[i] = sv;
        }
        return;
    }
    for (uint32_t i = start; i < end; i++) slots[i] = CH_SV_UNDEFINED;
}

static inline uint32_t *ch_inline_slots(uint8_t *cage, uint32_t object) {
    return (uint32_t *)(cage + object + sizeof(ChObjectCell));
}

static inline uint32_t *ch_overflow_slots(uint8_t *cage, uint32_t overflow) {
    return (uint32_t *)(cage + overflow + sizeof(ChSmallValueArrayCell));
}

/* Copies the values of the first n slots of an object, as ch_copy_values. */
static inline int ch_copy_slots(uint8_t *cage, uint32_t *restrict to, const ChPlainObject *o, uint32_t n) {
    const uint32_t inlineCount = n < o->cell.header.aux ? n : o->cell.header.aux;
    const uint32_t end = n - inlineCount < o->overflowLen ? n : inlineCount + o->overflowLen;
    if (!ch_copy_values(cage, to, ch_inline_slots(cage, o->off), inlineCount)) return 0;
    if (end > inlineCount && !ch_copy_values(cage, to + inlineCount, ch_overflow_slots(cage, o->cell.overflow), end - inlineCount)) return 0;
    for (uint32_t i = end; i < n; i++) to[i] = CH_SV_UNDEFINED;
    return 1;
}

/* Whether Object.prototype is as it was when the VM started, without a prototype. Then only the name `__proto__` has a
 * setter there, and no property is read-only or enumerable. */
static inline int ch_object_proto_is_pristine(const ChVmState *vm) {
    if (vm->objectProto == 0u) return 0;
    ChObjectCell op;
    memcpy(&op, vm->cageBase + vm->objectProto, sizeof(op));
    return op.header.extra == vm->pristineObjectProtoShape && op.proto == 0u;
}

static CH_NOINLINE int ch_find_shape_is_simple(const ChVmState *vm, ChShapeDesc *d) {
    int simple = d->special == 0u && d->defaultAttrsOnly != 0u && d->propCount == d->tableCount;
    const ChPropEntry *entries = ch_prop_entries(vm->shapeStore, d->table);
    for (uint32_t i = 0; simple && i < d->tableCount; i++) {
        simple = entries[i].slot == i && ch_name_kind(vm->atomStore, entries[i].atom) == CH_NAME_PLAIN;
    }
    d->simple = simple ? CH_SHAPE_SIMPLE_YES : CH_SHAPE_SIMPLE_NO;
    return simple;
}

/* Whether slot i of the shape is property i for all properties, and all of them are plain names of writable,
 * enumerable, and configurable properties. */
static inline int ch_shape_is_simple(const ChVmState *vm, uint32_t shapeId) {
    ChShapeDesc *d = ch_shape_at(vm->shapeStore, shapeId);
    if (__builtin_expect(d->simple == CH_SHAPE_SIMPLE_UNKNOWN, 0)) return ch_find_shape_is_simple(vm, d);
    return d->simple == CH_SHAPE_SIMPLE_YES;
}

/* ---- Memory ---- */

#define CH_SV_ARRAY_BYTES(cap) ((sizeof(ChSmallValueArrayCell) + (size_t)(cap) * 4u + 7u) & ~(size_t)7u)
#define CH_ARRAY_BYTES         ((sizeof(ChArrayCell) + 7u) & ~(size_t)7u)
#define CH_OBJECT_BYTES(cap)   ((sizeof(ChObjectCell) + (size_t)(cap) * 4u + 7u) & ~(size_t)7u)

/* Gets memory for new cells. Returns 0 when the nursery has not enough, and under gcStress. Each new cell needs
 * vm->allocFlags in its header. */
static inline uint32_t ch_take(ChVmState *vm, size_t bytes) {
    const uint32_t off = vm->nurseryPtr;
    if (vm->gcStress != 0u || bytes > (size_t)(vm->nurseryEnd - off)) return 0u;
    vm->nurseryPtr = off + (uint32_t)bytes;
    return off;
}

/* The bytes of an array with `n` elements: the storage, and then the array cell. */
static inline size_t ch_list_bytes(uint32_t n) {
    return CH_SV_ARRAY_BYTES(n < 4u ? 4u : n) + CH_ARRAY_BYTES;
}

/* Writes an array with `n` elements at `off`. The caller writes the elements to *slots. Returns the array cell. */
static uint32_t ch_put_list(ChVmState *vm, uint32_t off, uint32_t n, uint32_t **slots) {
    uint8_t *const cage = vm->cageBase;
    const uint32_t cap = n < 4u ? 4u : n;
    const ChSmallValueArrayCell storage = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, n, 0u };
    memcpy(cage + off, &storage, sizeof(storage));
    *slots = (uint32_t *)(cage + off + sizeof(storage));
    for (uint32_t i = n; i < cap; i++) (*slots)[i] = CH_SV_UNDEFINED;
    const uint32_t array = off + (uint32_t)CH_SV_ARRAY_BYTES(cap);
    const ChArrayCell cell = { { CH_CELL_ARRAY, vm->allocFlags, CH_ELEM_PACKED_SV, n }, off, vm->arrayProto };
    memcpy(cage + array, &cell, sizeof(cell));
    return array;
}

static inline size_t ch_name_bytes(const ChAtomStore *atoms, uint32_t atom) {
    return (sizeof(ChStringInlineCell) + (size_t)CH_ATOM_LEN(&atoms->metas[atom]) + 7u) & ~(size_t)7u;
}

/* Writes the string of a name at `off`. Returns its bytes. */
static size_t ch_put_name(ChVmState *vm, uint32_t off, uint32_t atom) {
    const ChAtomStore *const atoms = vm->atomStore;
    const ChAtomMeta m = atoms->metas[atom];
    const uint32_t len = CH_ATOM_LEN(&m);
    const int isAscii = CH_ATOM_IS_ASCII(&m);
    const ChStringInlineCell cell = {
        { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | (isAscii ? CH_FLAG_ASCII : 0u)), 0u, len },
        0u,
        isAscii && len > 0u ? atom : 0u,
    };
    memcpy(vm->cageBase + off, &cell, sizeof(cell));
    if (len > 0u) memcpy(vm->cageBase + off + sizeof(cell), atoms->bytes + m.off, len);
    return ch_name_bytes(atoms, atom);
}

/* The memory of a cache in ChVmState, which exists after the first use. JSVM frees it. */
static void *ch_new_cache(size_t count, size_t size) {
    void *cache = calloc(count, size);
    if (cache == NULL) abort();
    return cache;
}

ChMegaGetEntry *ch_ensure_mega_get_cache(ChVmState *vm) {
    if (vm->megaGetCache == NULL) {
        vm->megaGetCache = (ChMegaGetEntry *)ch_new_cache(CH_MEGA_GET_SIZE, sizeof(ChMegaGetEntry));
    }
    return vm->megaGetCache;
}

ChMegaSetEntry *ch_ensure_mega_set_cache(ChVmState *vm) {
    if (vm->megaSetCache == NULL) {
        vm->megaSetCache = (ChMegaSetEntry *)ch_new_cache(CH_MEGA_SET_SIZE, sizeof(ChMegaSetEntry));
    }
    return vm->megaSetCache;
}

ChAbsentCacheEntry *ch_ensure_absent_cache(ChVmState *vm) {
    if (vm->absentCache == NULL) {
        vm->absentCache = (ChAbsentCacheEntry *)ch_new_cache(CH_ABSENT_CACHE_SIZE, sizeof(ChAbsentCacheEntry));
    }
    return vm->absentCache;
}

ChByValEntry *ch_ensure_byval_get(ChVmState *vm) {
    if (vm->byValGet == NULL) {
        vm->byValGet = (ChByValEntry *)ch_new_cache(CH_BYVAL_CACHE_SIZE, sizeof(ChByValEntry));
    }
    return vm->byValGet;
}

ChByValEntry *ch_ensure_byval_set(ChVmState *vm) {
    if (vm->byValSet == NULL) {
        vm->byValSet = (ChByValEntry *)ch_new_cache(CH_BYVAL_CACHE_SIZE, sizeof(ChByValEntry));
    }
    return vm->byValSet;
}

static inline void ch_cache_ascii_inline_atom(uint8_t *cage, uint64_t keyVal, uint32_t atom) {
    if (atom == 0u || !ch_is_string(keyVal)) return;
    const uint32_t off = ch_as_ptr(keyVal);
    if (off == 0u) return;
    ChStringInlineCell sc;
    memcpy(&sc, cage + off, sizeof(sc));
    if (sc.header.kind == CH_CELL_STRING_INLINE && (sc.header.flags & CH_FLAG_ASCII) != 0u &&
        sc.header.extra > 0u && sc.pad == 0u) {
        memcpy(cage + off + offsetof(ChStringInlineCell, pad), &atom, 4);
    }
}

/* ---- Prototype holders in active PICs ---- */

static inline uint32_t ch_proto_holder_hash(uint32_t off) {
    return (off >> 3) * 2654435761u;
}

static int ch_proto_holder_contains(const ChVmState *vm, uint32_t off) {
    if (vm->picProtoHolderCount == 0u || vm->picProtoHolders == NULL || off == 0u) return 0;
    const uint32_t mask = vm->picProtoHolderCap - 1u;
    const uint32_t *const entries = vm->picProtoHolders;
    for (uint32_t h = ch_proto_holder_hash(off) & mask;; h = (h + 1u) & mask) {
        const uint32_t e = entries[h];
        if (e == 0u) return 0;
        if (e == off) return 1;
    }
}

static void ch_proto_holder_grow(ChVmState *vm) {
    const uint32_t oldCap = vm->picProtoHolderCap;
    const uint32_t newCap = oldCap == 0u ? 64u : oldCap * 2u;
    uint32_t *const next = (uint32_t *)ch_new_cache(newCap, sizeof(uint32_t));
    const uint32_t mask = newCap - 1u;
    for (uint32_t i = 0; i < oldCap; i++) {
        const uint32_t e = vm->picProtoHolders[i];
        if (e == 0u) continue;
        uint32_t h = ch_proto_holder_hash(e) & mask;
        while (next[h] != 0u) h = (h + 1u) & mask;
        next[h] = e;
    }
    free(vm->picProtoHolders);
    vm->picProtoHolders = next;
    vm->picProtoHolderCap = newCap;
}

static void ch_proto_holder_insert(ChVmState *vm, uint32_t off) {
    if (vm->picProtoHolderCap == 0u ||
        (uint64_t)(vm->picProtoHolderCount + 1u) * 10u >= (uint64_t)vm->picProtoHolderCap * 7u) {
        ch_proto_holder_grow(vm);
    }
    const uint32_t mask = vm->picProtoHolderCap - 1u;
    uint32_t *const entries = vm->picProtoHolders;
    for (uint32_t h = ch_proto_holder_hash(off) & mask;; h = (h + 1u) & mask) {
        if (entries[h] == off) return;
        if (entries[h] == 0u) {
            entries[h] = off;
            vm->picProtoHolderCount++;
            return;
        }
    }
}

int ch_is_proto_holder_in_pic(const ChVmState *vm, uint32_t off) {
    if (off == 0u || vm->picProtoHolderCount == 0u) return 0;
    if ((vm->cageBase[off + offsetof(ChCellHeader, flags)] & CH_FLAG_PROTO_HOLDER) == 0u) return 0;
    return ch_proto_holder_contains(vm, off);
}

void ch_mark_proto_chain_in_pic(ChVmState *vm, uint32_t protoOff) {
    uint8_t *const cage = vm->cageBase;
    uint32_t cur = protoOff;
    for (int steps = 0; cur != 0u && steps < 64; steps++) {
        ChObjectCell obj;
        memcpy(&obj, cage + cur, sizeof(obj));
        if ((obj.header.flags & CH_FLAG_PROTO_HOLDER) != 0u && ch_proto_holder_contains(vm, cur)) return;
        if (obj.header.kind != CH_CELL_OBJECT) return;
        if ((obj.header.flags & CH_FLAG_PROTO_HOLDER) == 0u) {
            obj.header.flags |= CH_FLAG_PROTO_HOLDER;
            cage[cur + offsetof(ChCellHeader, flags)] = obj.header.flags;
        }
        ch_proto_holder_insert(vm, cur);
        if ((obj.header.flags & CH_FLAG_OLD_GEN) == 0u) {
            vm->hasNurseryProtoInPIC = 1u;
        }
        cur = obj.proto;
    }
}

void ch_clear_proto_holders_in_pic(ChVmState *vm) {
    if (vm->picProtoHolderCount != 0u && vm->picProtoHolders != NULL) {
        memset(vm->picProtoHolders, 0, (size_t)vm->picProtoHolderCap * sizeof(uint32_t));
        vm->picProtoHolderCount = 0u;
    }
    vm->hasNurseryProtoInPIC = 0u;
}

void ch_free_proto_holders_in_pic(ChVmState *vm) {
    free(vm->picProtoHolders);
    vm->picProtoHolders = NULL;
    vm->picProtoHolderCap = 0u;
    vm->picProtoHolderCount = 0u;
    vm->hasNurseryProtoInPIC = 0u;
}

/* ---- C-side PIC and shared property cache recording ---- */

static inline int ch_pic_kind_is_proto_keyed(uint32_t kind) {
    return kind == CH_PIC_PROTO_INLINE || kind == CH_PIC_PROTO_DEEP_INLINE || kind == CH_PIC_PROTO_OVERFLOW ||
           kind == CH_PIC_PROTO_ACCESSOR || kind == CH_PIC_PROTO_SLOT_ACCESSOR || kind == CH_PIC_PROTO_ABSENT ||
           kind == CH_PIC_ADD_INLINE_PROTO;
}

static void ch_record_pic(ChVmState *vm, ChPic4 *ic, uint32_t shapeId, uint32_t kind, uint32_t slot, uint32_t aux) {
    if (ic == NULL || CH_SHAPE_IS_DICT(shapeId)) return;
    if (kind == CH_PIC_ADD_INLINE && CH_SHAPE_IS_DICT(aux)) return;
    if ((kind == CH_PIC_PROTO_ABSENT || kind == CH_PIC_HOLDER_ABSENT) && CH_SHAPE_IS_DICT(slot)) return;
    const uint32_t epoch = vm->picEpoch;
    /* Preserve active megamorphic sentinel in slot 0. */
    if (ic->entries[0].shapeId == CH_PIC_MEGA_SENTINEL && (ic->entries[0].kindEpoch >> 8) == epoch) return;
    const int isProtoKeyed = ch_pic_kind_is_proto_keyed(kind);
    if (isProtoKeyed && aux != 0u) {
        ch_mark_proto_chain_in_pic(vm, aux);
    }
    const ChPicEntry entry = { shapeId, aux, slot, (epoch << 8) | (kind & 0xffu) };
    for (int i = 0; i < 4; i++) {
        const uint32_t curKe = ic->entries[i].kindEpoch;
        const uint32_t curKind = curKe & 0xffu;
        if (curKind == CH_PIC_EMPTY || (curKe >> 8) != epoch) {
            ic->entries[i] = entry;
            return;
        }
        if (ic->entries[i].shapeId == shapeId) {
            if (curKind == CH_PIC_NATIVE_PROTO_INLINE) continue;
            const int curProtoKeyed = ch_pic_kind_is_proto_keyed(curKind) || curKind >= CH_PIC_PROTO_METHOD;
            if (!isProtoKeyed || !curProtoKeyed || ic->entries[i].aux == aux) {
                ic->entries[i] = entry;
                return;
            }
        }
    }
    ic->entries[3] = entry;
}

static void ch_record_mega_get(
    ChVmState *vm, uint32_t shapeId, uint32_t atomId, uint32_t kind, uint32_t slot, uint32_t aux, uint32_t holderShape
) {
    const int isProtoKind = kind == CH_PIC_PROTO_INLINE || kind == CH_PIC_PROTO_DEEP_INLINE ||
                            kind == CH_PIC_PROTO_OVERFLOW || kind == CH_PIC_PROTO_SLOT_ACCESSOR ||
                            kind == CH_PIC_PROTO_DEEP_ACCESSOR;
    if (aux != 0u && isProtoKind) {
        ch_mark_proto_chain_in_pic(vm, aux);
    }
    const uint32_t hashKey = (aux != 0u && isProtoKind && ((shapeId & 0xC0000000u) == 0u || CH_SHAPE_IS_DICT(shapeId)))
        ? (shapeId ^ aux)
        : ((shapeId == 0u && aux != 0u) ? aux : shapeId);
    const uint32_t idx = CH_MEGA_GET_INDEX(hashKey, atomId);
    const uint32_t epoch = vm->picEpoch;
    const ChMegaGetEntry entry = { shapeId, atomId, aux, slot, (epoch << 8) | (kind & 0xffu), holderShape };
    ChMegaGetEntry *const cache = ch_ensure_mega_get_cache(vm);
    cache[idx] = entry;
    if (kind == CH_PIC_PROTO_INLINE && aux != 0u && (shapeId & 0xC0000000u) == 0u && !CH_SHAPE_IS_DICT(shapeId)) {
        const uint32_t primaryIdx = CH_MEGA_GET_INDEX(shapeId, atomId);
        if (primaryIdx != idx) {
            const ChMegaGetEntry cur = cache[primaryIdx];
            if ((cur.kindEpoch >> 8) != epoch || (cur.shapeId == shapeId && cur.atomId == atomId)) {
                cache[primaryIdx] = entry;
            }
        }
    }
}

static void ch_record_mega_set(
    ChVmState *vm, uint32_t shapeId, uint32_t atomId, uint32_t kind, uint32_t slot, uint32_t aux, int defaultAttrs, uint32_t protoGuard
) {
    if (kind == CH_PIC_ADD_INLINE || kind == CH_PIC_ADD_INLINE_PROTO || kind == CH_PIC_ADD_OVERFLOW) {
        if (CH_SHAPE_IS_DICT(shapeId)) return;
        if (kind != CH_PIC_ADD_INLINE_PROTO && CH_SHAPE_IS_DICT(aux)) return;
    }
    if (aux != 0u && kind == CH_PIC_ADD_INLINE_PROTO) {
        ch_mark_proto_chain_in_pic(vm, aux);
    }
    const uint32_t idx = CH_MEGA_SET_INDEX(shapeId, atomId);
    const uint32_t ke = (vm->picEpoch << 8) | (kind & 0xffu);
    ChMegaSetEntry *const cache = ch_ensure_mega_set_cache(vm);
    cache[idx] = (ChMegaSetEntry){
        shapeId, atomId, aux, slot, ke,
        kind == CH_PIC_ADD_OVERFLOW ? protoGuard : (defaultAttrs ? 1u : 0u),
    };
}

/* ---- Reads and writes in functions without inline caches ---- */

/* Runs the native getter of `acc`. Returns 0 when Swift must run it, which also throws the errors. */
static int ch_native_getter(const ChVmState *vm, const ChAccessorCell *acc, uint64_t recv, uint64_t *outVal) {
    const uint8_t *const cage = vm->cageBase;
    const uint32_t getter = acc->header.aux >> CH_ACC_AUX_GETTER_SHIFT, off = ch_as_ptr(recv);
    if (getter == 0u) return chamois_coll_size(vm, acc->getterFnId, recv, outVal);
    if (!ch_is_object(recv) || off == 0u) return 0;
    if (getter == CH_GETTER_AB_BYTE_LENGTH) {
        ChCellHeader buffer;
        memcpy(&buffer, cage + off, sizeof(buffer));
        if (buffer.kind != CH_CELL_ARRAY_BUFFER || (buffer.aux & CH_AB_AUX_SHARED) != 0u) return 0;
        *outVal = ch_f64_to_u64_nonan((buffer.flags & CH_FLAG_DETACHED) != 0u ? 0.0 : (double)buffer.extra);
        return 1;
    }
    if (getter == CH_GETTER_DV_BUFFER) {
        if (cage[off] != CH_CELL_DATA_VIEW) return 0;
        ChDataViewCell view;
        memcpy(&view, cage + off, sizeof(view));
        *outVal = view.buffer != 0u ? CH_PTAG_OBJECT | (uint64_t)view.buffer : CH_ETAG_UNDEFINED;
        return 1;
    }
    if (cage[off] != CH_CELL_TYPED_ARRAY) return 0;
    ChTypedArrayCell array;
    memcpy(&array, cage + off, sizeof(array));
    if (getter == CH_GETTER_TA_BUFFER) {
        *outVal = array.buffer != 0u ? CH_PTAG_OBJECT | (uint64_t)array.buffer : CH_ETAG_UNDEFINED;
        return 1;
    }
    if (getter == CH_GETTER_TA_BYTE_OFFSET) {
        if (array.buffer == 0u) return 0;
        ChCellHeader buffer;
        memcpy(&buffer, cage + array.buffer, sizeof(buffer));
        /* Swift knows if an array of a buffer that can change its length is out of bounds. */
        if ((buffer.flags & (CH_FLAG_DETACHED | CH_FLAG_AB_RESIZABLE)) != 0u) return 0;
        *outVal = ch_f64_to_u64_nonan((double)array.byteOffset);
        return 1;
    }
    const double len = (double)ch_typed_array_live_len(cage, off);
    *outVal = ch_f64_to_u64_nonan(getter == CH_GETTER_TA_BYTE_LENGTH ? len * (double)ch_typed_array_elem_size(array.header.aux) : len);
    return getter == CH_GETTER_TA_LENGTH || getter == CH_GETTER_TA_BYTE_LENGTH;
}

int ch_plain_get_prop_cached(
    ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, ChPic4 *ic, int recordCache, uint64_t *outVal
) {
    if (globalAtom == 0u || !ch_is_object(objVal)) return 0;
    const uint32_t recvOff = ch_as_ptr(objVal);
    if (recvOff == 0u) return 0;
    ChPlainObject recv;
    const ChDictShape *recvDict = NULL;
    if (!ch_plain_or_dict_object_at(vm, recvOff, &recv, &recvDict)) return 0;
    const uint32_t recvShape = recv.cell.header.extra;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (ch_plain_or_dict_find(vm, &recv, recvDict, globalAtom, &slot, &attrs)) {
        const uint32_t inlineCap = recv.cell.header.aux;
        if (slot >= inlineCap && slot - inlineCap >= recv.overflowLen) return 0;
        const uint32_t sv = ch_plain_slot(cage, &recv, slot);
        if (sv == CH_SV_EMPTY) return 0;
        if (ch_sv_object_kind(cage, sv) != CH_CELL_ACCESSOR) {
            if (recordCache) {
                const int isInline = slot < inlineCap;
                const uint32_t kind = isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW;
                const uint32_t cacheSlot = isInline ? slot : slot - inlineCap;
                ch_record_mega_get(vm, recvShape, globalAtom, kind, cacheSlot, 0u, 0u);
                if (ic != NULL) ch_record_pic(vm, ic, recvShape, kind, cacheSlot, 0u);
            }
            *outVal = ch_unpack_sv(cage, sv);
            return 1;
        }
        ChAccessorCell acc;
        memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
        if (acc.fastGetterId != CH_NO_ACCESSOR_FN) return 0;
        if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0u) {
            if (recordCache && recvDict == NULL) {
                ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_OWN_ACCESSOR, slot, 0u, 0u);
                if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_OWN_ACCESSOR, slot, 0u);
            }
            *outVal = ch_unpack_sv(cage, acc.getterFnId);
            return acc.getterFnId == CH_SV_UNDEFINED ? 1 : 3;
        }
        if (acc.getterFnId == CH_NO_ACCESSOR_FN) {
            if (recordCache && recvDict == NULL) {
                ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_OWN_ACCESSOR, slot, 0u, 0u);
                if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_OWN_ACCESSOR, slot, 0u);
            }
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
        return ch_native_getter(vm, &acc, objVal, outVal);
    }

    const uint32_t firstProto = recv.cell.proto;
    if (firstProto == 0u) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    uint32_t cur = firstProto;
    uint32_t firstProtoShape = 0u;
    int allChainPlainForCache = 1;
    for (uint32_t hop = 1u; hop <= 15u; hop++) {
        ChPlainObject p;
        const ChDictShape *pDict = NULL;
        if (!ch_plain_or_dict_object_at(vm, cur, &p, &pDict)) return 0;
        if (hop == 1u) firstProtoShape = p.cell.header.extra;
        if (pDict != NULL || (p.cell.header.flags & CH_FLAG_NATIVE_STATE) != 0u) allChainPlainForCache = 0;
        uint32_t pSlot = 0u;
        uint8_t pAttrs = 0u;
        if (ch_plain_or_dict_find(vm, &p, pDict, globalAtom, &pSlot, &pAttrs)) {
            const uint32_t inlineCap = p.cell.header.aux;
            if (pSlot >= inlineCap && pSlot - inlineCap >= p.overflowLen) return 0;
            const uint32_t sv = ch_plain_slot(cage, &p, pSlot);
            if (sv == CH_SV_EMPTY) return 0;
            const uint32_t holderShape = p.cell.header.extra;
            if (ch_sv_object_kind(cage, sv) != CH_CELL_ACCESSOR) {
                if (recordCache && pDict == NULL) {
                    if (pSlot < inlineCap) {
                        if (hop == 1u) {
                            ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_PROTO_INLINE, pSlot, firstProto, holderShape);
                            if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_PROTO_INLINE, pSlot, firstProto);
                        } else if (allChainPlainForCache && pSlot < 65535u) {
                            const uint32_t packed = ((hop - 1u) << 16) | pSlot;
                            ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_PROTO_DEEP_INLINE, packed, firstProto, holderShape);
                            if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_PROTO_DEEP_INLINE, packed, firstProto);
                        }
                    } else if (allChainPlainForCache) {
                        const uint32_t ovfIdx = pSlot - inlineCap;
                        if (ovfIdx < 65535u) {
                            const uint32_t packed = ((hop - 1u) << 16) | ovfIdx;
                            ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_PROTO_OVERFLOW, packed, firstProto, holderShape);
                            if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_PROTO_OVERFLOW, packed, firstProto);
                        }
                    }
                }
                *outVal = ch_unpack_sv(cage, sv);
                return 1;
            }
            ChAccessorCell acc;
            memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
            if (acc.fastGetterId != CH_NO_ACCESSOR_FN) return 0;
            if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0u) {
                if (recordCache && pDict == NULL && recvDict == NULL) {
                    if (hop == 1u && pSlot < inlineCap) {
                        ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_PROTO_SLOT_ACCESSOR, pSlot, firstProto, holderShape);
                        if (ic != NULL) ch_record_pic(vm, ic, recvShape, CH_PIC_PROTO_SLOT_ACCESSOR, pSlot, firstProto);
                    } else if (allChainPlainForCache && pSlot < 65535u) {
                        const uint32_t packed = ((hop - 1u) << 16) | pSlot;
                        ch_record_mega_get(vm, recvShape, globalAtom, CH_PIC_PROTO_DEEP_ACCESSOR, packed, firstProto, holderShape);
                    }
                }
                *outVal = ch_unpack_sv(cage, acc.getterFnId);
                return acc.getterFnId == CH_SV_UNDEFINED ? 1 : 3;
            }
            if (acc.getterFnId == CH_NO_ACCESSOR_FN) {
                *outVal = CH_ETAG_UNDEFINED;
                return 1;
            }
            return ch_native_getter(vm, &acc, objVal, outVal);
        }
        cur = p.cell.proto;
        if (cur == 0u) {
            if (recordCache && allChainPlainForCache) {
                ch_mark_proto_chain_in_pic(vm, firstProto);
                if (ic != NULL) {
                    ch_record_pic(vm, ic, recvShape, CH_PIC_PROTO_ABSENT, firstProtoShape, firstProto);
                }
                ChAbsentCacheEntry *const ac = ch_ensure_absent_cache(vm);
                const uint32_t idx = (((recvShape * 2654435761u) ^ (globalAtom * 2246822519u)) >> 23) &
                                     (CH_ABSENT_CACHE_SIZE - 1u);
                ac[idx] = (ChAbsentCacheEntry){ recvShape, globalAtom, firstProto, firstProtoShape, vm->picEpoch, 0u };
            }
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
    }
    return 0;
}

int ch_shape_get_prop_cold(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, uint64_t *outVal) {
    return ch_plain_get_prop_cached((ChVmState *)vm, cage, objVal, globalAtom, NULL, 0, outVal);
}

/* ---- Reads that no cache keeps ---- */

// @ref LLP 0003#reads-that-no-cache-keeps -- which reads Swift must do, because it puts them in a cache

/* The value of a property that the object `o` has, as ch_get_prop_uncached returns it. */
static int ch_read_found_prop(const ChVmState *vm, const ChPlainObject *o, const ChPropEntry *prop, uint64_t recv, int isData, uint64_t *outVal) {
    const uint8_t *const cage = vm->cageBase;
    const uint32_t sv = ch_plain_slot(cage, o, prop->slot);
    if (isData) {
        *outVal = ch_unpack_sv(cage, sv);
        return 1;
    }
    ChAccessorCell acc;
    memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
    if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u) return ch_native_getter(vm, &acc, recv, outVal);
    *outVal = ch_unpack_sv(cage, acc.getterFnId);
    return acc.getterFnId == CH_SV_UNDEFINED ? 1 : 3;
}

/* The prototype of a function without an object for its properties, or 0 when C does not know it. */
static uint32_t ch_default_function_proto(const ChVmState *vm, uint32_t fnId) {
    const uint32_t id = ch_resolve_dense_fn_id(vm, fnId);
    if (id != UINT32_MAX) {
        const ChFuncMeta *fm = &vm->funcs[id];
        const int isPlain = (fm->pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) != 0u && (fm->pad1 & CH_FUNC_PAD1_REALM_MASK) == (uint16_t)vm->padFast;
        return isPlain ? vm->functionProto : 0u;
    }
    const uint32_t mapped = fnId - vm->mappedBaseFnId;
    if (vm->mappedFuncTable == NULL || fnId < vm->mappedBaseFnId || mapped >= vm->mappedFuncCount || vm->mappedRealmPad != vm->padFast) return 0u;
    return ch_mapped_is_plain_fn(vm, mapped) ? vm->functionProto : 0u;
}

/* The object after `cur` on a prototype chain where `cur` is no plain object. *own gets the object that has the properties
 * of `cur`, or 0. Returns 0 when Swift must do the read: `cur` is a proxy or a native function, or it can have the
 * property without an entry in a shape. */
static int ch_exotic_holder(const ChVmState *vm, uint32_t cur, const uint8_t *name, uint32_t len, uint32_t *own, uint32_t *proto) {
    const uint8_t *const cage = vm->cageBase;
    const uint8_t first = len > 0u ? name[0] : 0u;
    const int isDigit = first >= '0' && first <= '9';
    ChCellHeader hdr;
    memcpy(&hdr, cage + cur, sizeof(hdr));
    *own = 0u;
    switch (hdr.kind) {
    case CH_CELL_CLOSURE: {
        ChClosureCell fn;
        memcpy(&fn, cage + cur, sizeof(fn));
        if ((len == 9u && (memcmp(name, "prototype", 9) == 0 || memcmp(name, "arguments", 9) == 0)) ||
            (len == 6u && memcmp(name, "caller", 6) == 0)) {
            return 0;
        }
        *own = fn.pad;
        if (fn.pad != 0u) return 1;
        if ((len == 4u && memcmp(name, "name", 4) == 0) || (len == 6u && memcmp(name, "length", 6) == 0)) return 0;
        *proto = ch_default_function_proto(vm, hdr.extra);
        return *proto != 0u;
    }
    case CH_CELL_ARRAY: {
        ChArrayCell array;
        memcpy(&array, cage + cur, sizeof(array));
        if (isDigit || (len == 6u && memcmp(name, "length", 6) == 0)) return 0;
        *proto = array.proto;
        if ((hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0u) return 1;
        if (array.storage == 0u) return 0;
        memcpy(own, cage + array.storage + offsetof(ChSmallValueArrayCell, pad), 4);
        return *own != 0u;
    }
    case CH_CELL_TYPED_ARRAY:
        /* A name that is the text of a number is never a property: "1", "-0", "1.5", "NaN", "Infinity". */
        if (isDigit || first == '-' || first == 'N' || first == 'I' || (hdr.flags & CH_FLAG_TA_HAS_PROPS) != 0u || hdr.aux >= 12u) return 0;
        *proto = vm->typedArraySubProtos[hdr.aux];
        return *proto != 0u;
    case CH_CELL_ARRAY_BUFFER:
        if ((hdr.aux & CH_AB_AUX_HAS_PROPS) != 0u) return 0;
        *proto = (hdr.aux & CH_AB_AUX_SHARED) != 0u ? vm->sharedArrayBufferProto : vm->arrayBufferProto;
        return *proto != 0u;
    case CH_CELL_DATA_VIEW:
        if ((hdr.flags & CH_FLAG_TA_HAS_PROPS) != 0u) return 0;
        *proto = vm->dataViewProto;
        return *proto != 0u;
    default:
        return 0;
    }
}

/* The part of ch_get_prop_uncached for functions and for objects that are not plain. */
static int ch_get_prop_of_exotic(const ChVmState *vm, uint64_t recv, uint32_t atom, int cached, uint64_t *outVal) {
    const uint8_t *const cage = vm->cageBase;
    const uint8_t *const name = vm->atomStore->bytes + vm->atomStore->metas[atom].off;
    const uint32_t len = CH_ATOM_LEN(&vm->atomStore->metas[atom]);
    uint32_t cur = ch_as_ptr(recv);
    const uint32_t kind = cage[cur];
    if (kind == CH_CELL_TYPED_ARRAY || kind == CH_CELL_ARRAY_BUFFER) cached = 0; /* they have no cache entries */
    uint32_t firstOwn = 0u;
    for (uint32_t hop = 0u, objects = 0u; hop < 16u; hop++) {
        if (cur == 0u) {
            /* CH_PIC_HOLDER_ABSENT */
            if (cached && objects == 2u && firstOwn == 0u && kind != CH_CELL_DATA_VIEW) return 0;
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
        uint32_t own = cur, proto = 0u;
        const int isPlain = cage[cur] == CH_CELL_OBJECT;
        if (!isPlain && !ch_exotic_holder(vm, cur, name, len, &own, &proto)) return 0;
        if (hop == 0u) firstOwn = own;
        if (own != 0u) {
            ChPlainObject o;
            if (!ch_plain_object_at(vm, own, &o)) return 0;
            objects++;
            const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, atom);
            if (prop != NULL) {
                const int isData = ch_sv_object_kind(cage, ch_plain_slot(cage, &o, prop->slot)) != CH_CELL_ACCESSOR;
                /* The Swift lookup caches a data property of the receiver and of its prototype. */
                if (cached && isData &&
                    (objects == 1u || (hop == 1u && isPlain && (o.cell.header.flags & CH_FLAG_OLD_GEN) != 0u &&
                                       (kind != CH_CELL_CLOSURE || prop->slot < o.cell.header.aux)))) {
                    return 0;
                }
                return ch_read_found_prop(vm, &o, prop, recv, isData, outVal);
            }
            if (isPlain || cage[cur] == CH_CELL_CLOSURE) proto = o.cell.proto;
        }
        cur = proto;
    }
    return 0;
}

/* The part of ch_get_prop_uncached for plain objects with `cached`: names that an object without a prototype does not
 * have, and native getters after the first prototype. */
static int ch_get_prop_of_plain(const ChVmState *vm, uint64_t recv, uint32_t atom, uint64_t *outVal) {
    const uint8_t *const cage = vm->cageBase;
    uint32_t cur = ch_as_ptr(recv);
    for (uint32_t hop = 0u; hop < 8u; hop++) {
        ChPlainObject o;
        if (!ch_plain_object_at(vm, cur, &o)) return 0;
        const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, atom);
        if (prop != NULL) {
            const uint32_t sv = ch_plain_slot(cage, &o, prop->slot);
            if (hop < 2u || ch_sv_object_kind(cage, sv) != CH_CELL_ACCESSOR) return 0;
            ChAccessorCell acc;
            memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
            return (acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u && ch_native_getter(vm, &acc, recv, outVal);
        }
        cur = o.cell.proto;
        if (cur == 0u) {
            *outVal = CH_ETAG_UNDEFINED;
            return hop == 0u;
        }
    }
    return 0;
}

int ch_get_prop_uncached(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint32_t globalAtom, int cached, uint64_t *outVal) {
    if (globalAtom == 0u || (!ch_is_object(objVal) && !ch_is_closure(objVal)) || ch_as_ptr(objVal) == 0u) return 0;
    if (cage[ch_as_ptr(objVal)] != CH_CELL_OBJECT) return ch_get_prop_of_exotic(vm, objVal, globalAtom, cached, outVal);
    return cached ? ch_get_prop_of_plain(vm, objVal, globalAtom, outVal) : ch_shape_get_prop_cold(vm, cage, objVal, globalAtom, outVal);
}

int ch_get_elem_uncached(const ChVmState *vm, const uint8_t *cage, uint64_t objVal, uint64_t key, uint64_t *outVal) {
    if (!ch_is_string(key) || (!ch_is_object(objVal) && !ch_is_closure(objVal))) return 0;
    const uint32_t off = ch_as_ptr(objVal), keyOff = ch_as_ptr(key);
    if (off == 0u || keyOff == 0u || cage[off] == CH_CELL_OBJECT) return 0;
    ChStringInlineCell sc;
    memcpy(&sc, cage + keyOff, sizeof(sc));
    if (sc.header.kind != CH_CELL_STRING_INLINE || (sc.header.flags & CH_FLAG_ASCII) == 0u || sc.header.extra == 0u || sc.pad == 0u) return 0;
    return ch_get_prop_of_exotic(vm, objVal, sc.pad, 0, outVal);
}

/* Whether a write of a name that an object does not have adds a property: no object on the prototype chain from
 * `proto` has a setter or a read-only property with this name, and every node on the chain is a plain object. */
static int ch_chain_allows_add(const ChVmState *vm, uint32_t proto, uint32_t atom) {
    for (int hop = 0; proto != 0u; hop++) {
        ChPlainObject o;
        if (hop == 8 || !ch_plain_object_at(vm, proto, &o)) return 0;
        const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, atom);
        if (prop != NULL) {
            const uint32_t inlineCap = o.cell.header.aux;
            if (prop->slot >= inlineCap && prop->slot - inlineCap >= o.overflowLen) return 0;
            if ((o.cell.header.flags & CH_FLAG_FROZEN) != 0u ||
                (prop->attrs & CH_PROP_WRITABLE) == 0u ||
                ch_sv_object_kind(vm->cageBase, ch_plain_slot(vm->cageBase, &o, prop->slot)) == CH_CELL_ACCESSOR) {
                return 0;
            }
        }
        proto = o.cell.proto;
    }
    return 1;
}

/* Gives the object a new property in the next slot. */
static int ch_add_slot(ChVmState *vm, const ChPlainObject *o, uint32_t newShape, uint32_t slot, uint32_t sv) {
    const uint32_t inlineCap = o->cell.header.aux;
    if (slot >= inlineCap) {
        if (!ch_add_overflow_slot(vm, o->off, newShape, slot - inlineCap, sv)) return 0;
        ch_note_ctor_overflow(vm, o->off, slot);
        return 1;
    }
    uint8_t *const cage = vm->cageBase;
    memcpy(cage + o->off + sizeof(ChObjectCell) + (size_t)slot * 4u, &sv, 4);
    memcpy(cage + o->off + offsetof(ChCellHeader, extra), &newShape, 4);
    ch_check_write_barrier(vm, o->off, sv);
    return 1;
}

int ch_plain_set_prop_cached(
    ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine, ChPic4 *ic, int recordCache
) {
    if (globalAtom == 0u || !ch_is_object(objVal) || vm->padFast != 1u) return 0;
    const uint32_t off = ch_as_ptr(objVal);
    if (off == vm->globalObj || off == vm->arrayProto || off == vm->objectProto || off == vm->stringProto ||
        off == vm->regexpProto) {
        return 0;
    }
    uint8_t *const cage = vm->cageBase;
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (!ch_plain_or_dict_object_at(vm, off, &o, &dict) || (o.cell.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u) return 0;
    const uint32_t oldShape = o.cell.header.extra;
    const uint32_t inlineCap = o.cell.header.aux;
    uint32_t sv;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (ch_plain_or_dict_find(vm, &o, dict, globalAtom, &slot, &attrs)) {
        if ((attrs & CH_PROP_WRITABLE) == 0u || (isDefine && attrs != CH_PROP_DEFAULT_ATTRS)) return 0;
        if (slot >= inlineCap && slot - inlineCap >= o.overflowLen) return 0;
        if (ch_sv_object_kind(cage, ch_plain_slot(cage, &o, slot)) == CH_CELL_ACCESSOR) return 0;
        if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
        const uint32_t holder = slot < inlineCap ? off : o.cell.overflow;
        const size_t at = slot < inlineCap ? sizeof(ChObjectCell) + (size_t)slot * 4u
                                           : sizeof(ChSmallValueArrayCell) + (size_t)(slot - inlineCap) * 4u;
        memcpy(cage + holder + at, &sv, 4);
        ch_check_write_barrier(vm, holder, sv);
        if (recordCache) {
            const int defaultAttrs = attrs == CH_PROP_DEFAULT_ATTRS;
            const int isInline = slot < inlineCap;
            const uint32_t kind = isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW;
            const uint32_t cacheSlot = isInline ? slot : slot - inlineCap;
            ch_record_mega_set(vm, oldShape, globalAtom, kind, cacheSlot, 0u, defaultAttrs, 0u);
            if (ic != NULL) ch_record_pic(vm, ic, oldShape, kind, cacheSlot, 0u);
        }
        return 1;
    }
    /* Adding a new property to a dictionary shape renews its id and may wrap/sweep: handle in Swift. */
    if (dict != NULL) return 0;
    if ((o.cell.header.flags & CH_FLAG_NON_EXTENSIBLE) != 0u) return 0;
    if (!isDefine && !ch_chain_allows_add(vm, o.cell.proto, globalAtom)) return 0;
    const uint32_t newSlot = o.shape->propCount;
    const uint32_t newShape = ch_shape_with_property(vm->shapeStore, oldShape, globalAtom, CH_PROP_DEFAULT_ATTRS, 0, inlineCap);
    if (newShape == CH_SHAPE_NONE) return 0;
    const uint32_t savedNursery = vm->nurseryPtr;
    if (!ch_try_pack_sv_fast(vm, val, &sv)) return 0;
    if (!ch_add_slot(vm, &o, newShape, newSlot, sv)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    if (recordCache) {
        if (isDefine) {
            if (newSlot < inlineCap) {
                ch_record_mega_set(vm, oldShape, globalAtom, CH_PIC_ADD_INLINE, newSlot, newShape, 1, 0u);
                if (ic != NULL) ch_record_pic(vm, ic, oldShape, CH_PIC_ADD_INLINE, newSlot, newShape);
            }
        } else {
            if (newSlot < inlineCap && newSlot < 256u && newShape < (1u << 24)) {
                const uint32_t packed = (newShape << 8) | newSlot;
                if (o.cell.proto != 0u) ch_mark_proto_chain_in_pic(vm, o.cell.proto);
                ch_record_mega_set(vm, oldShape, globalAtom, CH_PIC_ADD_INLINE_PROTO, packed, o.cell.proto, 1, 0u);
                if (ic != NULL) ch_record_pic(vm, ic, oldShape, CH_PIC_ADD_INLINE_PROTO, packed, o.cell.proto);
            } else if (newSlot >= inlineCap && (newSlot - inlineCap) < 0x10000u) {
                const uint32_t ovfIdx = newSlot - inlineCap;
                if (o.cell.proto != 0u) ch_mark_proto_chain_in_pic(vm, o.cell.proto);
                ch_record_mega_set(vm, oldShape, globalAtom, CH_PIC_ADD_OVERFLOW, (inlineCap << 16) | ovfIdx, newShape, 0, o.cell.proto);
            }
        }
    }
    return 1;
}

int ch_shape_set_prop_cold(ChVmState *vm, uint64_t objVal, uint32_t globalAtom, uint64_t val, int isDefine) {
    return ch_plain_set_prop_cached(vm, objVal, globalAtom, val, isDefine, NULL, 0);
}

void ch_record_byval_get(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint32_t atom) {
    if (atom == 0u || !ch_is_string(keyVal)) return;
    ch_cache_ascii_inline_atom(vm->cageBase, keyVal, atom);
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (!ch_plain_or_dict_object(vm, objVal, &o, &dict)) return;
    const uint8_t *const cage = vm->cageBase;
    const uint32_t shapeId = o.cell.header.extra;
    uint64_t lo, hi, hi2, hi3;
    uint32_t len, cIdx;
    if (!ch_byval_pack_key(cage, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, shapeId)) return;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (!ch_plain_or_dict_find(vm, &o, dict, atom, &slot, &attrs)) {
        uint32_t protoShape = 0u;
        if (o.cell.proto != 0u) {
            ChPlainObject p;
            if (!ch_plain_object_at(vm, o.cell.proto, &p) || p.cell.proto != 0u) return;
            if (ch_shape_find(vm->shapeStore, p.shape, atom) != NULL) return;
            protoShape = p.cell.header.extra;
            ch_mark_proto_chain_in_pic(vm, o.cell.proto);
        }
        ChByValEntry entry = {
            lo, hi, hi2, hi3, shapeId, o.cell.proto, 0u, (vm->picEpoch << 8) | (CH_PIC_PROTO_ABSENT & 0xffu), len, protoShape
        };
        ch_byval_store(ch_ensure_byval_get(vm), cIdx, &entry);
        return;
    }
    const uint32_t inlineCap = o.cell.header.aux;
    if (slot >= inlineCap && slot - inlineCap >= o.overflowLen) return;
    const uint32_t sv = ch_plain_slot(cage, &o, slot);
    if (sv == CH_SV_EMPTY || ch_sv_object_kind(cage, sv) == CH_CELL_ACCESSOR) return;
    const uint32_t kind = slot < inlineCap ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW;
    const uint32_t slotIdx = slot < inlineCap ? slot : slot - inlineCap;
    ChByValEntry entry = {
        lo, hi, hi2, hi3, shapeId, 0u, slotIdx, (vm->picEpoch << 8) | (kind & 0xffu), len, 0u
    };
    ch_byval_store(ch_ensure_byval_get(vm), cIdx, &entry);
}

void ch_record_byval_set(ChVmState *vm, uint32_t oldShape, uint64_t objVal, uint64_t keyVal, uint32_t atom) {
    if (atom == 0u || !ch_is_string(keyVal)) return;
    ch_cache_ascii_inline_atom(vm->cageBase, keyVal, atom);
    if (!ch_is_object(objVal) || vm->padFast != 1u) return;
    const uint32_t off = ch_as_ptr(objVal);
    if (off == 0u || off == vm->arrayProto || off == vm->objectProto || off == vm->stringProto ||
        off == vm->regexpProto || off == vm->globalObj) {
        return;
    }
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (!ch_plain_or_dict_object_at(vm, off, &o, &dict) || (o.cell.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u) return;
    const uint32_t newShape = o.cell.header.extra;
    const int isNew = newShape != oldShape;
    if (isNew) {
        if (dict != NULL || CH_SHAPE_IS_DICT(oldShape)) return;
        const ChShapeDesc *oldDesc = ch_shape_desc(vm->shapeStore, oldShape);
        if (oldDesc == NULL || oldDesc->special != 0u) return;
        if ((o.cell.header.flags & CH_FLAG_NON_EXTENSIBLE) != 0u) return;
        if (!ch_chain_allows_add(vm, o.cell.proto, atom)) return;
    }
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (!ch_plain_or_dict_find(vm, &o, dict, atom, &slot, &attrs) || (attrs & CH_PROP_WRITABLE) == 0u) return;
    const uint32_t inlineCap = o.cell.header.aux;
    if (slot >= inlineCap && slot - inlineCap >= o.overflowLen) return;
    const uint32_t sv = ch_plain_slot(vm->cageBase, &o, slot);
    if (sv == CH_SV_EMPTY || ch_sv_object_kind(vm->cageBase, sv) == CH_CELL_ACCESSOR) return;
    uint64_t lo, hi, hi2, hi3;
    uint32_t len, cIdx;
    if (!ch_byval_pack_key(vm->cageBase, keyVal, &lo, &hi, &hi2, &hi3, &len, &cIdx, oldShape)) return;
    if (slot >= inlineCap) {
        const uint32_t ovIdx = slot - inlineCap;
        if (isNew) {
            if (ovIdx >= 0x10000u) return;
            if (o.cell.proto != 0u) ch_mark_proto_chain_in_pic(vm, o.cell.proto);
            ChByValEntry entry = {
                lo, hi, hi2, hi3, oldShape, newShape, ovIdx | (inlineCap << 16),
                (vm->picEpoch << 8) | (CH_PIC_ADD_OVERFLOW & 0xffu), len, o.cell.proto
            };
            ch_byval_store(ch_ensure_byval_set(vm), cIdx, &entry);
            return;
        }
        ChByValEntry entry = {
            lo, hi, hi2, hi3, oldShape, 0u, ovIdx, (vm->picEpoch << 8) | (CH_PIC_OWN_OVERFLOW & 0xffu), len, 0u
        };
        ch_byval_store(ch_ensure_byval_set(vm), cIdx, &entry);
        return;
    }
    if (isNew && o.cell.proto != 0u) {
        ch_mark_proto_chain_in_pic(vm, o.cell.proto);
    }
    const uint32_t kind = isNew ? CH_PIC_ADD_INLINE : CH_PIC_OWN_INLINE;
    ChByValEntry entry = {
        lo, hi, hi2, hi3, oldShape, isNew ? newShape : 0u, slot, (vm->picEpoch << 8) | (kind & 0xffu), len,
        isNew ? o.cell.proto : 0u
    };
    ch_byval_store(ch_ensure_byval_set(vm), cIdx, &entry);
}

/* ---- hasOwnProperty and `in` ---- */

/* Keeps the answer for ch_ownkey_lookup. The key is not more than 16 ASCII bytes. */
static void ch_ownkey_store(ChVmState *vm, uint32_t shapeId, uint64_t lo, uint64_t hi, uint32_t len, int present) {
    if (vm->ownKeyCache == NULL) vm->ownKeyCache = (ChOwnKeyEntry *)ch_new_cache(CH_OWNKEY_CACHE_SIZE, sizeof(ChOwnKeyEntry));
    vm->ownKeyCache[ch_ownkey_index(lo, hi, len, shapeId)] =
        (ChOwnKeyEntry){lo, hi, shapeId, len, present ? CH_OWNKEY_PRESENT : CH_OWNKEY_ABSENT, 0u};
}

int ch_object_has_own_cold(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t *out) {
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (!ch_plain_or_dict_object(vm, objVal, &o, &dict)) return 0;
    const uint32_t atom = ch_key_atom(vm, keyVal, 0);
    if (atom == 0u) return 0;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    const int present = ch_plain_or_dict_find(vm, &o, dict, atom, &slot, &attrs);
    uint64_t lo, hi;
    uint32_t len;
    if (ch_ownkey_pack(vm->cageBase, keyVal, &lo, &hi, &len)) ch_ownkey_store(vm, o.cell.header.extra, lo, hi, len, present);
    *out = present ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

int ch_object_has_property_cold(ChVmState *vm, uint64_t keyVal, uint64_t objVal, uint64_t *out) {
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (!ch_plain_or_dict_object(vm, objVal, &o, &dict)) return 0;
    const uint32_t atom = ch_key_atom(vm, keyVal, 0);
    if (atom == 0u) return 0;
    uint64_t lo, hi;
    uint32_t len;
    const int cacheable = ch_ownkey_pack(vm->cageBase, keyVal, &lo, &hi, &len);
    for (int depth = 0; depth < 16; depth++) {
        uint32_t slot = 0u;
        uint8_t attrs = 0u;
        const int present = ch_plain_or_dict_find(vm, &o, dict, atom, &slot, &attrs);
        if (cacheable) ch_ownkey_store(vm, o.cell.header.extra, lo, hi, len, present);
        if (present || o.cell.proto == 0u) {
            *out = present ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        if (!ch_plain_or_dict_object_at(vm, o.cell.proto, &o, &dict)) return 0;
    }
    return 0;
}

/* ---- Private names ---- */

/* A private field is an own data property with an atom that no other name has. So these functions look only at the
 * shape of the object itself. The entries that they make have the kinds of normal own properties, except that the key
 * for definitions has an atom of its own: a write with the key of the field must not add it. */
// @ref LLP 0003#private-names -- one cache entry for each shape and key, in all modes

static inline ChSymbolCell ch_private_key(const ChVmState *vm, uint64_t key) {
    ChSymbolCell cell;
    memcpy(&cell, vm->cageBase + ch_as_ptr(key), sizeof(cell));
    return cell;
}

int ch_private_get(const ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t *outVal) {
    ChPlainObject o;
    if (!ch_plain_object(vm, objVal, &o)) return 0;
    const uint32_t atom = ch_private_key(vm, key).atomId;
    const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, atom);
    if (prop == NULL) return 0;
    const uint32_t sv = ch_plain_slot(vm->cageBase, &o, prop->slot);
    if (ch_sv_is_special(vm->cageBase, sv)) return 0;
    if (vm->megaGetCache != NULL) {
        const uint32_t inlineCap = o.cell.header.aux;
        const int isInline = prop->slot < inlineCap;
        const uint32_t kind = isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW;
        const ChMegaGetEntry entry = {
            o.cell.header.extra, atom, 0u, isInline ? prop->slot : prop->slot - inlineCap, (vm->picEpoch << 8) | kind, 0u,
        };
        vm->megaGetCache[CH_MEGA_GET_INDEX(entry.shapeId, atom)] = entry;
    }
    *outVal = ch_unpack_sv(vm->cageBase, sv);
    return 1;
}

static void ch_private_note_set(const ChVmState *vm, uint32_t shape, uint32_t atom, uint32_t kind, uint32_t slot, uint32_t aux, uint32_t pad) {
    if (vm->megaSetCache == NULL) return;
    const ChMegaSetEntry entry = { shape, atom, aux, slot, (vm->picEpoch << 8) | kind, pad };
    vm->megaSetCache[CH_MEGA_SET_INDEX(shape, atom)] = entry;
}

static int ch_private_define(ChVmState *vm, uint64_t objVal, const ChSymbolCell *key, uint64_t val) {
    ChPlainObject o;
    const uint32_t atom = key->header.extra;
    if (!ch_is_object(objVal) || !ch_open_object_at(vm, ch_as_ptr(objVal), &o) || ch_shape_find(vm->shapeStore, o.shape, atom) != NULL) return 0;
    const uint32_t oldShape = o.cell.header.extra, slot = o.shape->propCount, inlineCap = o.cell.header.aux;
    const uint32_t newShape = ch_shape_with_property(vm->shapeStore, oldShape, atom, CH_PROP_WRITABLE, 0, inlineCap);
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t sv;
    if (newShape == CH_SHAPE_NONE || !ch_try_pack_sv_fast(vm, val, &sv)) return 0;
    if (!ch_add_slot(vm, &o, newShape, slot, sv)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    if (slot < inlineCap && !CH_SHAPE_IS_DICT(oldShape) && !CH_SHAPE_IS_DICT(newShape)) {
        ch_private_note_set(vm, oldShape, key->atomId, CH_PIC_ADD_INLINE, slot, newShape, CH_MEGA_SET_DEFINE_KEY);
    }
    return 1;
}

int ch_private_set(ChVmState *vm, uint64_t objVal, uint64_t keyVal, uint64_t val) {
    const ChSymbolCell key = ch_private_key(vm, keyVal);
    if ((key.header.aux & CH_SYMBOL_PRIVATE_DEFINE) != 0u) return ch_private_define(vm, objVal, &key, val);
    ChPlainObject o;
    if (!ch_plain_object(vm, objVal, &o) || (o.cell.header.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u) return 0;
    uint8_t *const cage = vm->cageBase;
    const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, key.atomId);
    uint32_t sv;
    if (prop == NULL || (prop->attrs & CH_PROP_WRITABLE) == 0u || ch_sv_is_special(cage, ch_plain_slot(cage, &o, prop->slot)) ||
        !ch_try_pack_sv_fast(vm, val, &sv)) {
        return 0;
    }
    const uint32_t inlineCap = o.cell.header.aux;
    const int isInline = prop->slot < inlineCap;
    const uint32_t slot = isInline ? prop->slot : prop->slot - inlineCap;
    if (!isInline && slot >= o.overflowLen) return 0;
    const uint32_t holder = isInline ? o.off : o.cell.overflow;
    memcpy(cage + holder + (isInline ? sizeof(ChObjectCell) : sizeof(ChSmallValueArrayCell)) + (size_t)slot * 4u, &sv, 4);
    ch_check_write_barrier(vm, holder, sv);
    ch_private_note_set(vm, o.cell.header.extra, key.atomId, isInline ? CH_PIC_OWN_INLINE : CH_PIC_OWN_OVERFLOW, slot, 0u, 0u);
    return 1;
}

int ch_private_in(const ChVmState *vm, uint64_t objVal, uint64_t key, uint64_t *out) {
    ChPlainObject o;
    if (ch_private_key_bits(vm->cageBase, key) == 0u || !ch_plain_object(vm, objVal, &o)) return 0;
    *out = ch_shape_find(vm->shapeStore, o.shape, ch_private_key(vm, key).atomId) != NULL ? CH_ETAG_TRUE : CH_ETAG_FALSE;
    return 1;
}

/* ---- Definitions of properties ---- */

enum { CH_FIELD_VALUE, CH_FIELD_WRITABLE, CH_FIELD_ENUMERABLE, CH_FIELD_CONFIGURABLE, CH_FIELD_GET, CH_FIELD_SET, CH_FIELDS };

/* Finds the atoms of the field names, and checks that the Object.prototype of the start has none of them. */
static int ch_find_field_atoms(ChVmState *vm) {
    static const char *const names[CH_FIELDS] = {"value", "writable", "enumerable", "configurable", "get", "set"};
    const ChShapeDesc *proto = ch_shape_desc(vm->shapeStore, vm->pristineObjectProtoShape);
    if (proto == NULL) return 0;
    for (uint32_t i = 0; i < CH_FIELDS; i++) {
        const uint32_t atom = ch_atom_intern(vm->atomStore, (const uint8_t *)names[i], strlen(names[i]));
        if (ch_shape_find(vm->shapeStore, proto, atom) != NULL) return 0;
        vm->descFieldAtoms[i] = atom;
    }
    return 1;
}

/* Reads a property descriptor that is a plain object with only data properties, when Object.prototype has none of the
 * fields. A field that the descriptor does not have is undefined. Returns the fields that it has as bits, or -1. */
static inline __attribute__((always_inline)) int ch_read_descriptor(ChVmState *vm, uint64_t descVal, uint32_t fields[CH_FIELDS]) {
    ChPlainObject desc;
    if (!ch_plain_object(vm, descVal, &desc) || desc.cell.proto != vm->objectProto || !ch_object_proto_is_pristine(vm)) return -1;
    if (vm->descFieldAtoms[0] == 0u && !ch_find_field_atoms(vm)) {
        vm->descFieldAtoms[0] = 0u;
        return -1;
    }
    /* The entry of a new VM has shape 0, and an object without properties has no fields. */
    ChDescriptorLayout *const layout = &vm->descriptorLayouts[desc.cell.header.extra & (CH_DESCRIPTOR_LAYOUTS - 1u)];
    if (layout->shape != desc.cell.header.extra) {
        const ChPropEntry *entries = ch_prop_entries(vm->shapeStore, desc.shape->table);
        ChDescriptorLayout found = {desc.cell.header.extra, 0u, {0u}, 0u};
        if (desc.shape->tableCount > 32u) return -1;
        for (uint32_t i = 0; i < desc.shape->tableCount; i++) {
            for (uint32_t k = 0; k < CH_FIELDS; k++) {
                if (entries[i].atom != vm->descFieldAtoms[k]) continue;
                if (entries[i].slot > 255u) return -1;
                found.has |= (uint8_t)(1u << k);
                found.slots[k] = (uint8_t)entries[i].slot;
                break;
            }
        }
        *layout = found;
    }
    for (uint32_t k = 0; k < CH_FIELDS; k++) fields[k] = CH_SV_UNDEFINED;
    for (uint32_t has = layout->has; has != 0u; has &= has - 1u) {
        const uint32_t k = (uint32_t)__builtin_ctz(has);
        fields[k] = ch_plain_slot(vm->cageBase, &desc, layout->slots[k]);
        if (ch_sv_is_special(vm->cageBase, fields[k])) return -1;
    }
    return layout->has;
}

/* A field of a descriptor that is a boolean or absent. Other values need ToBoolean. */
static inline int ch_sv_is_flag(uint32_t sv) {
    return sv == CH_SV_TRUE || sv == CH_SV_FALSE || sv == CH_SV_UNDEFINED;
}

int ch_object_define_property(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out, int isReflect) {
    ChPlainObject o;
    uint32_t fields[CH_FIELDS];
    if (argc < 3u || !ch_is_object(args[0]) || !ch_open_object_at(vm, ch_as_ptr(args[0]), &o)) return 0;
    const int has = ch_read_descriptor(vm, args[2], fields);
    if (has < 0) return 0;
    const uint32_t writable = fields[CH_FIELD_WRITABLE], enumerable = fields[CH_FIELD_ENUMERABLE], configurable = fields[CH_FIELD_CONFIGURABLE];
    if (!ch_sv_is_flag(writable) || !ch_sv_is_flag(enumerable) || !ch_sv_is_flag(configurable)) return 0;
    const uint32_t attrs = (writable == CH_SV_TRUE ? CH_PROP_WRITABLE : 0u) | (enumerable == CH_SV_TRUE ? CH_PROP_ENUMERABLE : 0u) |
        (configurable == CH_SV_TRUE ? CH_PROP_CONFIGURABLE : 0u);
    const int isAccessor = (has & (1 << CH_FIELD_GET | 1 << CH_FIELD_SET)) != 0;
    uint8_t *const cage = vm->cageBase;
    if (isAccessor) {
        if (vm->gcStress != 0u || (has & (1 << CH_FIELD_VALUE | 1 << CH_FIELD_WRITABLE)) != 0) return 0;
        for (uint32_t k = CH_FIELD_GET; k <= CH_FIELD_SET; k++) {
            if (fields[k] != CH_SV_UNDEFINED && ((fields[k] & CH_STAG_MASK) != CH_STAG_CLOSURE || (fields[k] & ~7u) == 0u) &&
                ch_sv_object_kind(cage, fields[k]) != CH_CELL_NATIVE_FN) {
                return 0;
            }
        }
    }
    const uint32_t atom = ch_key_atom(vm, args[1], 1);
    if (atom == 0u || ch_shape_find(vm->shapeStore, o.shape, atom) != NULL) return 0;
    const uint32_t slot = o.shape->propCount;
    const uint32_t newShape = ch_shape_with_property(vm->shapeStore, o.cell.header.extra, atom, attrs, isAccessor, o.cell.header.aux);
    if (newShape == CH_SHAPE_NONE) return 0;
    const uint32_t savedNursery = vm->nurseryPtr;
    uint32_t sv = fields[CH_FIELD_VALUE];
    if (isAccessor) {
        const uint32_t acc = ch_take(vm, sizeof(ChAccessorCell));
        if (acc == 0u) return 0;
        const int hasGet = fields[CH_FIELD_GET] != CH_SV_UNDEFINED, hasSet = fields[CH_FIELD_SET] != CH_SV_UNDEFINED;
        const uint16_t aux = (uint16_t)((hasGet ? CH_ACC_AUX_JS_GETTER : 0u) | (hasSet ? CH_ACC_AUX_JS_SETTER : 0u));
        const ChAccessorCell cell = {
            { CH_CELL_ACCESSOR, vm->allocFlags, aux, 0u },
            hasGet ? fields[CH_FIELD_GET] : CH_NO_ACCESSOR_FN,
            hasSet ? fields[CH_FIELD_SET] : CH_NO_ACCESSOR_FN,
            CH_NO_ACCESSOR_FN,
            CH_NO_ACCESSOR_FN,
        };
        memcpy(cage + acc, &cell, sizeof(cell));
        sv = acc | CH_STAG_OBJECT;
    } else {
        ch_unshare_boxed_double(cage, sv);
    }
    if (!ch_add_slot(vm, &o, newShape, slot, sv)) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    *out = isReflect ? CH_ETAG_TRUE : args[0];
    return 1;
}

int ch_object_get_own_property_descriptor(ChVmState *vm, const uint64_t *args, uint32_t argc, uint64_t *out) {
    ChPlainObject o;
    if (argc < 2u || vm->gcStress != 0u || vm->objectProto == 0u || !ch_plain_object(vm, args[0], &o) || o.off == vm->globalObj) return 0;
    uint8_t *const cage = vm->cageBase;
    const uint32_t atom = ch_key_atom(vm, args[1], 0);
    if (atom == 0u) return 0;
    const ChPropEntry *prop = ch_shape_find(vm->shapeStore, o.shape, atom);
    if (prop == NULL) {
        *out = CH_ETAG_UNDEFINED;
        return 1;
    }
    const uint32_t sv = ch_plain_slot(cage, &o, prop->slot);
    if (sv == CH_SV_EMPTY) return 0;
    uint32_t slots[4]; /* get, set, or value, writable. Then enumerable, configurable. */
    uint32_t shape = vm->dataPropDescShape;
    slots[0] = sv;
    slots[1] = (prop->attrs & CH_PROP_WRITABLE) != 0u ? CH_SV_TRUE : CH_SV_FALSE;
    if (ch_sv_object_kind(cage, sv) == CH_CELL_ACCESSOR) {
        ChAccessorCell acc;
        memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
        /* Swift has the function object of a native getter. */
        if ((acc.header.aux & CH_ACC_AUX_JS_GETTER) == 0u && acc.getterFnId != CH_NO_ACCESSOR_FN) return 0;
        if ((acc.header.aux & CH_ACC_AUX_JS_SETTER) == 0u && acc.setterFnId != CH_NO_ACCESSOR_FN) return 0;
        slots[0] = (acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0u ? acc.getterFnId : CH_SV_UNDEFINED;
        slots[1] = (acc.header.aux & CH_ACC_AUX_JS_SETTER) != 0u ? acc.setterFnId : CH_SV_UNDEFINED;
        shape = vm->accessorPropDescShape;
    }
    slots[2] = (prop->attrs & CH_PROP_ENUMERABLE) != 0u ? CH_SV_TRUE : CH_SV_FALSE;
    slots[3] = (prop->attrs & CH_PROP_CONFIGURABLE) != 0u ? CH_SV_TRUE : CH_SV_FALSE;
    if (shape == 0u) return 0;
    const uint32_t off = ch_take(vm, CH_OBJECT_BYTES(4u));
    if (off == 0u) return 0;
    ch_unshare_boxed_double(cage, slots[0]);
    const ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, 4u, shape }, 0u, vm->objectProto };
    memcpy(cage + off, &cell, sizeof(cell));
    memcpy(cage + off + sizeof(cell), slots, sizeof(slots));
    *out = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

/* ---- Object.assign ---- */

#define CH_ASSIGN_MAX_PROPS 512u /* of one source, when the target has properties or a source is not simple */

/* What an assign does: property k of the source comes from slot from[k] and goes to slot to[k]. */
typedef struct {
    uint32_t count;
    uint32_t newShape;
    uint16_t from[CH_ASSIGN_MAX_PROPS];
    uint16_t to[CH_ASSIGN_MAX_PROPS];
} ChAssignPlan;

/* Finds the slots and the new shape of the target. With `addsAll`, no prototype of the target prevents a new property.
 * Can add shapes, but changes no object. */
static CH_NOINLINE int ch_plan_assign(ChVmState *vm, const ChPlainObject *t, const ChPlainObject *s, int isSpread, int addsAll, ChAssignPlan *plan) {
    ChShapeStore *const store = vm->shapeStore;
    const uint8_t *const cage = vm->cageBase;
    const uint32_t table = s->shape->table, n = s->shape->tableCount, inlineCap = t->cell.header.aux;
    uint32_t count = 0u;
    for (uint32_t i = 0; i < n; i++) {
        const ChPropEntry e = ch_prop_entries(store, table)[i];
        if ((e.attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, e.atom);
        if (kind == CH_NAME_INTERNAL) continue;
        /* `target.__proto__ = value` changes the prototype. */
        if ((kind == CH_NAME_PROTO && !isSpread) || kind == CH_NAME_HELPER || count == CH_ASSIGN_MAX_PROPS) return 0;
        const ChPropEntry *old = ch_shape_find(store, t->shape, e.atom);
        plan->from[count] = e.slot;
        if (old != NULL) {
            if ((old->attrs & CH_PROP_WRITABLE) == 0u || (isSpread && old->attrs != CH_PROP_DEFAULT_ATTRS)) return 0;
            if (ch_sv_is_special(cage, ch_plain_slot(cage, t, old->slot))) return 0;
            plan->to[count++] = old->slot;
            continue;
        }
        if (!addsAll && !ch_chain_allows_add(vm, t->cell.proto, e.atom)) return 0;
        plan->newShape = ch_shape_with_property(store, plan->newShape, e.atom, CH_PROP_DEFAULT_ATTRS, 0, inlineCap);
        if (plan->newShape == CH_SHAPE_NONE) return 0;
        plan->to[count++] = ch_shape_at(store, plan->newShape)->slot;
    }
    plan->count = count;
    return 1;
}

/* Gives an object without properties all n properties of the source, and its shape.
 * @ref LLP 0003#inline-slot-invariance -- two objects with one shape keep the same slots inline */
static inline __attribute__((always_inline)) int ch_assign_into_empty(ChVmState *vm, const ChPlainObject *t, const ChPlainObject *s, uint32_t n) {
    uint8_t *const cage = vm->cageBase;
    const uint32_t savedNursery = vm->nurseryPtr;
    const uint32_t inlineCount = n < t->cell.header.aux ? n : t->cell.header.aux, overflowLen = n - inlineCount;
    uint32_t *const slots = ch_inline_slots(cage, t->off);
    uint32_t overflow = 0u;
    if (overflowLen > 0u) {
        const uint32_t cap = overflowLen < 4u ? 4u : overflowLen;
        overflow = ch_take(vm, CH_SV_ARRAY_BYTES(cap));
        if (overflow == 0u) return 0;
        const ChSmallValueArrayCell cell = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, overflowLen, 0u };
        memcpy(cage + overflow, &cell, sizeof(cell));
        uint32_t *const to = ch_overflow_slots(cage, overflow);
        if (!ch_copy_values(cage, to, ch_overflow_slots(cage, s->cell.overflow), overflowLen)) {
            vm->nurseryPtr = savedNursery;
            return 0;
        }
        ch_clear_slots(to, overflowLen, cap);
    }
    if (!ch_copy_values(cage, slots, ch_inline_slots(cage, s->off), inlineCount)) {
        ch_clear_slots(slots, 0u, inlineCount);
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    for (uint32_t i = 0; t->off >= vm->nurseryEnd && i < inlineCount; i++) ch_check_write_barrier(vm, t->off, slots[i]);
    if (overflow != 0u) {
        memcpy(cage + t->off + offsetof(ChObjectCell, overflow), &overflow, 4);
        ch_check_write_barrier(vm, t->off, overflow | CH_STAG_OBJECT);
        ch_note_ctor_overflow(vm, t->off, n - 1u);
    }
    memcpy(cage + t->off + offsetof(ChCellHeader, extra), &s->cell.header.extra, 4);
    return 1;
}

/* Where an assign writes the values of a source: value k goes to slot k, or to a slot of one of the lists. */
typedef struct {
    const uint8_t *cached;  /* of assignMergeCache, or NULL */
    const uint16_t *planned; /* of a plan, or NULL */
} ChAssignSlots;

static inline __attribute__((always_inline)) uint32_t ch_assign_slot(ChAssignSlots to, uint32_t k) {
    return to.cached != NULL ? to.cached[k] : to.planned != NULL ? to.planned[k] : k;
}

/* Whether no property that the assign replaces has a getter or a setter, or has no value yet. */
static inline __attribute__((always_inline)) int ch_can_replace(const ChVmState *vm, const ChPlainObject *t, ChAssignSlots to, uint32_t count) {
    const uint32_t oldSlots = t->shape->propCount;
    for (uint32_t i = 0; oldSlots > 0u && i < count; i++) {
        const uint32_t slot = ch_assign_slot(to, i);
        if (slot < oldSlots && ch_sv_is_special(vm->cageBase, ch_plain_slot(vm->cageBase, t, slot))) return 0;
    }
    return 1;
}

/* Writes the values to the target, and gives the target the new shape, which has `slots` slots. Keeps `t` up to date. */
static inline __attribute__((always_inline)) int ch_put_values(ChVmState *vm, ChPlainObject *t, uint32_t newShape, uint32_t slots, const uint32_t *values, ChAssignSlots to, uint32_t count) {
    uint8_t *const cage = vm->cageBase;
    const uint32_t target = t->off, inlineCap = t->cell.header.aux;
    /* The slots that are not inline. */
    const uint32_t overflowLen = slots > inlineCap ? slots - inlineCap : 0u;
    uint32_t overflow = t->cell.overflow;
    if (overflowLen > t->overflowLen) {
        uint32_t cap = 0u;
        if (overflow != 0u) memcpy(&cap, cage + overflow + offsetof(ChCellHeader, extra), 4);
        if (overflowLen > cap) {
            cap = overflowLen > cap * 2u ? overflowLen : cap * 2u;
            if (cap < 4u) cap = 4u;
            overflow = ch_take(vm, CH_SV_ARRAY_BYTES(cap));
            if (overflow == 0u) return 0;
            const ChSmallValueArrayCell cell = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, cap }, t->overflowLen, 0u };
            memcpy(cage + overflow, &cell, sizeof(cell));
            if (t->overflowLen > 0u) {
                memcpy(ch_overflow_slots(cage, overflow), ch_overflow_slots(cage, t->cell.overflow), (size_t)t->overflowLen * 4u);
            }
            memcpy(cage + target + offsetof(ChObjectCell, overflow), &overflow, 4);
            ch_check_write_barrier(vm, target, overflow | CH_STAG_OBJECT);
        } else {
            cap = overflowLen;
        }
        ch_clear_slots(ch_overflow_slots(cage, overflow), t->overflowLen, cap);
        memcpy(cage + overflow + offsetof(ChSmallValueArrayCell, len), &overflowLen, 4);
        ch_note_ctor_overflow(vm, target, slots - 1u);
        t->cell.overflow = overflow;
        t->overflowLen = overflowLen;
    }
    uint32_t *const inlineSlots = ch_inline_slots(cage, target), *const overflowSlots = ch_overflow_slots(cage, overflow);
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t slot = ch_assign_slot(to, i);
        if (slot < inlineCap) {
            inlineSlots[slot] = values[i];
        } else {
            overflowSlots[slot - inlineCap] = values[i];
        }
    }
    if (target >= vm->nurseryEnd || overflow >= vm->nurseryEnd) {
        for (uint32_t i = 0; i < count; i++) {
            ch_check_write_barrier(vm, ch_assign_slot(to, i) < inlineCap ? target : overflow, values[i]);
        }
    }
    memcpy(cage + target + offsetof(ChCellHeader, extra), &newShape, 4);
    t->cell.header.extra = newShape;
    t->shape = ch_shape_at(vm->shapeStore, newShape);
    return 1;
}

/* An assign that assignMergeCache does not have. Adds it to `entry` when this is not NULL. This function and
 * ch_assign_merge read the cells again: with pointers to the structs, the callers could not keep them in registers. */
static CH_NOINLINE int ch_assign_with_plan(ChVmState *vm, uint32_t target, uint32_t source, int isSpread, int addsAll, ChAssignMergeEntry *entry) {
    uint8_t *const cage = vm->cageBase;
    ChPlainObject targetObject, sourceObject;
    if (!ch_plain_object_at(vm, target, &targetObject) || !ch_plain_object_at(vm, source, &sourceObject)) return 0;
    ChPlainObject *const t = &targetObject;
    const ChPlainObject *const s = &sourceObject;
    ChAssignPlan plan;
    uint32_t values[CH_ASSIGN_MAX_PROPS];
    plan.newShape = t->cell.header.extra;
    if (!ch_plan_assign(vm, t, s, isSpread, addsAll, &plan)) return 0;
    const uint32_t slots = ch_shape_at(vm->shapeStore, plan.newShape)->propCount;
    if (entry != NULL && slots <= 255u) {
        ChAssignMergeEntry e = {t->cell.header.extra, s->cell.header.extra, plan.newShape, vm->picEpoch, t->cell.header.aux,
                                (uint8_t)plan.count, (uint8_t)slots, 1u, 0u, {0u}, {0u}};
        for (uint32_t i = 0; i < plan.count && i < CH_ASSIGN_MERGE_MAX_PROPS; i++) {
            e.dstSlots[i] = (uint8_t)plan.to[i];
            e.replaces |= (uint8_t)(plan.to[i] < t->shape->propCount);
        }
        *entry = e;
    }
    for (uint32_t i = 0; i < plan.count; i++) {
        values[i] = ch_plain_slot(cage, s, plan.from[i]);
        if (ch_sv_is_special(cage, values[i])) return 0;
        ch_unshare_boxed_double(cage, values[i]);
    }
    const ChAssignSlots to = {NULL, plan.to};
    return ch_can_replace(vm, t, to, plan.count) && ch_put_values(vm, t, plan.newShape, slots, values, to, plan.count);
}

/* An assign of more values than ch_assign_merge does itself, to an object without properties. */
static CH_NOINLINE int ch_assign_many_in_order(ChVmState *vm, uint32_t target, uint32_t source, uint32_t newShape, uint32_t n) {
    ChPlainObject t, s;
    uint32_t values[256];
    if (!ch_plain_object_at(vm, target, &t) || !ch_plain_object_at(vm, source, &s) || !ch_copy_slots(vm->cageBase, values, &s, n)) return 0;
    return ch_put_values(vm, &t, newShape, n, values, (ChAssignSlots){NULL, NULL}, n);
}

/* The entry of assignMergeCache for a source with a simple shape. It is valid when its shapes and its epoch are right. */
static inline ChAssignMergeEntry *ch_merge_entry(const ChVmState *vm, const ChPlainObject *t, const ChPlainObject *s) {
    return &vm->assignMergeCache[ch_assign_merge_hash(t->cell.header.extra, s->cell.header.extra, t->cell.header.aux)];
}

static inline int ch_merge_entry_is_valid(const ChVmState *vm, const ChAssignMergeEntry *e, const ChPlainObject *t, const ChPlainObject *s) {
    return e->valid != 0u && e->epoch == vm->picEpoch && e->targetShape == t->cell.header.extra &&
           e->srcShape == s->cell.header.extra && e->targetInlineCap == t->cell.header.aux;
}

/* An assign to an object that has properties, or that keeps a different number of slots inline than the source. With
 * `addsAll`, no prototype of the target prevents a new property. */
static CH_NOINLINE int ch_assign_merge(ChVmState *vm, uint32_t target, uint32_t source, int isSpread, int addsAll) {
    ChPlainObject t, s;
    if (!ch_plain_object_at(vm, target, &t) || !ch_plain_object_at(vm, source, &s)) return 0;
    const uint32_t n = s.shape->tableCount;
    /* An empty object gets the properties in their order. */
    const int inOrder = t.cell.header.extra == 0u;
    if (!addsAll || n > (inOrder ? 255u : CH_ASSIGN_MERGE_MAX_PROPS) || !ch_shape_is_simple(vm, s.cell.header.extra)) {
        return ch_assign_with_plan(vm, target, source, isSpread, addsAll, NULL);
    }
    if (__builtin_expect(vm->assignMergeCache == NULL, 0)) {
        vm->assignMergeCache = (ChAssignMergeEntry *)ch_new_cache(CH_ASSIGN_MERGE_CACHE_SIZE, sizeof(ChAssignMergeEntry));
    }
    ChAssignMergeEntry *const e = ch_merge_entry(vm, &t, &s);
    if (!ch_merge_entry_is_valid(vm, e, &t, &s)) return ch_assign_with_plan(vm, target, source, isSpread, addsAll, e);
    if (n > CH_ASSIGN_MERGE_MAX_PROPS) return ch_assign_many_in_order(vm, target, source, e->resultShape, n);
    uint32_t values[CH_ASSIGN_MERGE_MAX_PROPS];
    const ChAssignSlots to = {inOrder ? NULL : e->dstSlots, NULL};
    return ch_copy_slots(vm->cageBase, values, &s, n) && ch_can_replace(vm, &t, to, n) &&
        ch_put_values(vm, &t, e->resultShape, e->totalSlots, values, to, n);
}

static inline int ch_is_nullish(uint64_t v) {
    return v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL;
}

static inline int ch_assign_adds_all(const ChVmState *vm, const ChPlainObject *t, int isSpread) {
    return isSpread || (t->cell.proto == vm->objectProto && ch_object_proto_is_pristine(vm));
}

/* Copies the properties of the sources, with writes (Object.assign) or with definitions (`isSpread`). The code has no
 * safepoint, so the target does not move, and `t` stays valid from one source to the next. */
static CH_NOINLINE int ch_assign_sources(ChVmState *vm, uint32_t target, const uint64_t *sources, uint32_t count, int isSpread) {
    ChPlainObject t, s;
    if (!ch_open_object_at(vm, target, &t)) return 0;
    const int addsAll = ch_assign_adds_all(vm, &t, isSpread);
    for (uint32_t i = 0; i < count; i++) {
        if (ch_is_nullish(sources[i])) continue;
        if (!ch_plain_object(vm, sources[i], &s) || s.off == target) return 0;
        const uint32_t n = s.shape->tableCount;
        if (n == 0u) continue;
        /* The work of ch_assign_merge for a shape that the cache has, with the cells that are in registers already. */
        if (addsAll && t.cell.header.extra != 0u && n <= CH_ASSIGN_MERGE_MAX_PROPS && n <= s.cell.header.aux && vm->assignMergeCache != NULL) {
            const ChAssignMergeEntry *const e = ch_merge_entry(vm, &t, &s);
            if (ch_merge_entry_is_valid(vm, e, &t, &s)) {
                uint32_t values[CH_ASSIGN_MERGE_MAX_PROPS];
                const ChAssignSlots to = {e->dstSlots, NULL};
                if (!ch_copy_short_list(vm->cageBase, values, ch_inline_slots(vm->cageBase, s.off), n) ||
                    (e->replaces != 0u && !ch_can_replace(vm, &t, to, n)) ||
                    !ch_put_values(vm, &t, e->resultShape, e->totalSlots, values, to, n)) {
                    return 0;
                }
                continue;
            }
        }
        if (!ch_assign_merge(vm, target, s.off, isSpread, addsAll) || !ch_plain_object_at(vm, target, &t)) return 0;
    }
    return 1;
}

/* The usual first source: a copy of all its properties into an object without properties. Returns 0, with nothing
 * changed, when ch_assign_sources must do it. */
static inline __attribute__((always_inline)) int ch_assign_first(ChVmState *vm, uint32_t target, uint64_t source, int isSpread) {
    ChPlainObject s, t;
    uint32_t shape;
    if (target == 0u) return 0;
    memcpy(&shape, vm->cageBase + target + offsetof(ChCellHeader, extra), 4);
    if (shape != 0u || !ch_plain_object(vm, source, &s) || !ch_open_object_at(vm, target, &t) || t.cell.overflow != 0u) return 0;
    const uint32_t n = s.shape->tableCount, inlineCap = t.cell.header.aux, srcInline = s.cell.header.aux;
    return n > 0u && (n <= inlineCap ? n <= srcInline : inlineCap == srcInline) && n <= srcInline + s.overflowLen &&
        ch_shape_is_simple(vm, s.cell.header.extra) && ch_assign_adds_all(vm, &t, isSpread) && ch_assign_into_empty(vm, &t, &s, n);
}

int ch_object_assign(ChVmState *vm, uint64_t target, const uint64_t *sources, uint32_t count) {
    if (!ch_is_object(target)) return 0;
    const uint64_t *const end = sources + count;
    while (sources < end && ch_is_nullish(*sources)) sources++;
    if (sources < end && ch_assign_first(vm, ch_as_ptr(target), *sources, 0)) {
        do sources++; while (sources < end && ch_is_nullish(*sources));
    }
    return sources == end || ch_assign_sources(vm, ch_as_ptr(target), sources, (uint32_t)(end - sources), 0);
}

int ch_object_spread(ChVmState *vm, uint64_t target, uint64_t source) {
    if (!ch_is_object(target)) return 0;
    return ch_is_nullish(source) || ch_assign_first(vm, ch_as_ptr(target), source, 1) ||
        ch_assign_sources(vm, ch_as_ptr(target), &source, 1u, 1);
}

/* ---- Object rest ---- */

#define CH_REST_MAX_KEYS  64u
#define CH_REST_MAX_PROPS 256u

int ch_object_rest_cold(ChVmState *vm, uint64_t srcVal, uint64_t exclVal, uint64_t *out) {
    ChShapeStore *const store = vm->shapeStore;
    uint8_t *const cage = vm->cageBase;
    ChPlainObject s;
    if (vm->gcStress != 0u || vm->objectProto == 0u || !ch_plain_object(vm, srcVal, &s) || !ch_is_object(exclVal) || ch_as_ptr(exclVal) == 0u) return 0;
    /* The keys that the pattern names. The compiler makes this array. */
    ChArrayCell excluded;
    memcpy(&excluded, cage + ch_as_ptr(exclVal), sizeof(excluded));
    const uint32_t keyCount = excluded.header.extra;
    if (excluded.header.kind != CH_CELL_ARRAY || (excluded.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0u ||
        excluded.header.aux != CH_ELEM_PACKED_SV || keyCount > CH_REST_MAX_KEYS) {
        return 0;
    }
    uint32_t keys[CH_REST_MAX_KEYS];
    int cacheable = keyCount <= CH_OBJ_REST_MAX_EXCL;
    if (keyCount > 0u) {
        ChSmallValueArrayCell storage;
        if (excluded.storage == 0u) return 0;
        memcpy(&storage, cage + excluded.storage, sizeof(storage));
        if (storage.len < keyCount) return 0;
        for (uint32_t i = 0; i < keyCount; i++) {
            uint32_t sv;
            memcpy(&sv, cage + excluded.storage + sizeof(storage) + (size_t)i * 4u, 4);
            const uint64_t key = ch_unpack_sv(cage, sv);
            keys[i] = ch_key_atom(vm, key, 1);
            if (keys[i] == 0u) return 0;
            /* ch_obj_rest_fast reads the atom from the string cell. */
            uint32_t kept = 0u;
            if (ch_is_string(key) && cage[ch_as_ptr(key)] == CH_CELL_STRING_INLINE) {
                memcpy(&kept, cage + ch_as_ptr(key) + offsetof(ChStringInlineCell, pad), 4);
            }
            cacheable &= kept == keys[i];
        }
    }
    /* The other enumerable properties. */
    uint16_t slots[CH_REST_MAX_PROPS];
    uint32_t atoms[CH_REST_MAX_PROPS];
    uint32_t count = 0u;
    const ChPropEntry *entries = ch_prop_entries(store, s.shape->table);
    for (uint32_t i = 0; i < s.shape->tableCount; i++) {
        const ChPropEntry e = entries[i];
        if ((e.attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        uint32_t k = 0u;
        while (k < keyCount && keys[k] != e.atom) k++;
        if (k < keyCount) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, e.atom);
        if (kind == CH_NAME_INTERNAL) continue;
        if (count == CH_REST_MAX_PROPS || ch_sv_is_special(cage, ch_plain_slot(cage, &s, e.slot))) return 0;
        cacheable &= e.slot < 256u;
        atoms[count] = e.atom;
        slots[count++] = e.slot;
    }
    uint32_t inlineCap = count <= 4u ? 4u : (count + 3u) & ~3u;
    if (inlineCap > 32u) inlineCap = 32u;
    uint32_t shape = 0u;
    for (uint32_t i = 0; i < count; i++) {
        shape = ch_shape_with_property(store, shape, atoms[i], CH_PROP_DEFAULT_ATTRS, 0, inlineCap);
        if (shape == CH_SHAPE_NONE) return 0;
    }
    const uint32_t overflowLen = count > inlineCap ? count - inlineCap : 0u;
    const uint32_t off = ch_take(vm, CH_OBJECT_BYTES(inlineCap) + (overflowLen > 0u ? CH_SV_ARRAY_BYTES(overflowLen) : 0u));
    if (off == 0u) return 0;
    const uint32_t overflow = overflowLen > 0u ? off + (uint32_t)CH_OBJECT_BYTES(inlineCap) : 0u;
    const ChObjectCell cell = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)inlineCap, shape }, overflow, vm->objectProto };
    memcpy(cage + off, &cell, sizeof(cell));
    uint32_t *const inlineSlots = (uint32_t *)(cage + off + sizeof(cell));
    uint32_t *overflowSlots = NULL;
    if (overflow != 0u) {
        const ChSmallValueArrayCell storage = { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, overflowLen }, overflowLen, 0u };
        memcpy(cage + overflow, &storage, sizeof(storage));
        overflowSlots = (uint32_t *)(cage + overflow + sizeof(storage));
    }
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t sv = ch_plain_slot(cage, &s, slots[i]);
        ch_unshare_boxed_double(cage, sv);
        if (i < inlineCap) {
            inlineSlots[i] = sv;
        } else {
            overflowSlots[i - inlineCap] = sv;
        }
    }
    for (uint32_t i = count; i < inlineCap; i++) inlineSlots[i] = CH_SV_UNDEFINED;
    if (cacheable && count <= CH_OBJ_REST_MAX_COPY) {
        if (vm->objRestCache == NULL) vm->objRestCache = (ChObjRestEntry *)ch_new_cache(CH_OBJ_REST_CACHE_SIZE, sizeof(ChObjRestEntry));
        ChObjRestEntry *e = &vm->objRestCache[ch_obj_rest_hash(s.cell.header.extra, keys, keyCount)];
        memset(e, 0, sizeof(*e));
        for (uint32_t i = 0; i < keyCount; i++) e->exclAtoms[i] = keys[i];
        for (uint32_t i = 0; i < count; i++) e->srcSlots[i] = (uint8_t)slots[i];
        e->srcShapeId = s.cell.header.extra;
        e->dstShapeId = shape;
        e->epoch = vm->picEpoch;
        e->dstInlineCap = (uint16_t)inlineCap;
        e->exclCount = (uint8_t)keyCount;
        e->numCopy = (uint8_t)count;
        e->valid = 1u;
    }
    *out = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

/* ---- Keys, values, and entries ---- */

#define CH_KEYS_MAX 512u /* of a shape that is not simple */

/* The enumerable properties of a shape with a string as the name, in the order of Object.keys. */
typedef struct {
    uint32_t count;
    int inOrder;                /* property k is entry k of the shape */
    uint16_t entry[CH_KEYS_MAX];
} ChKeyList;

static CH_NOINLINE int ch_list_keys_in_order(const ChVmState *vm, const ChShapeDesc *shape, ChKeyList *list) {
    const ChPropEntry *entries = ch_prop_entries(vm->shapeStore, shape->table);
    uint32_t index[CH_KEYS_MAX]; /* of the first `indexes` keys */
    uint32_t indexes = 0u, count = 0u;
    if (shape->tableCount > CH_KEYS_MAX) return 0;
    for (uint32_t i = 0; i < shape->tableCount; i++) {
        if ((entries[i].attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, entries[i].atom);
        if (kind == CH_NAME_HELPER) return 0;
        if (kind != CH_NAME_INDEX) continue;
        const ChAtomMeta *m = &vm->atomStore->metas[entries[i].atom];
        const uint32_t value = ch_name_index(vm->atomStore->bytes + m->off, CH_ATOM_LEN(m));
        uint32_t at = indexes++;
        for (; at > 0u && index[at - 1u] > value; at--) {
            index[at] = index[at - 1u];
            list->entry[at] = list->entry[at - 1u];
        }
        index[at] = value;
        list->entry[at] = (uint16_t)i;
    }
    count = indexes;
    for (uint32_t i = 0; i < shape->tableCount; i++) {
        if ((entries[i].attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, entries[i].atom);
        if (kind == CH_NAME_PLAIN || kind == CH_NAME_PROTO) list->entry[count++] = (uint16_t)i;
    }
    list->count = count;
    list->inOrder = 0;
    return 1;
}

static inline int ch_list_keys(const ChVmState *vm, uint32_t shapeId, ChKeyList *list) {
    const ChShapeDesc *shape = ch_shape_at(vm->shapeStore, shapeId);
    if (!ch_shape_is_simple(vm, shapeId)) return ch_list_keys_in_order(vm, shape, list);
    list->count = shape->tableCount;
    list->inOrder = 1;
    return 1;
}

static inline ChPropEntry ch_key_entry(const ChVmState *vm, const ChShapeDesc *shape, const ChKeyList *list, uint32_t k) {
    return ch_prop_entries(vm->shapeStore, shape->table)[list->inOrder ? k : list->entry[k]];
}

/* The array of keys that objectKeysCache has for the shape, or 0. No script code can change this array. */
static inline uint32_t ch_cached_keys(const ChVmState *vm, uint32_t shapeId) {
    const ChObjectKeysCacheEntry *e = &vm->objectKeysCache[CH_OBJECT_KEYS_INDEX(shapeId)];
    return e->shape == shapeId ? e->keys : 0u;
}

static CH_NOINLINE int ch_list_keys_dict(const ChVmState *vm, const ChDictShape *dict, ChKeyList *list) {
    if (dict->liveCount > CH_KEYS_MAX || dict->entryCount > 65535u) return 0;
    const ChDictEntry *entries = dict->entries;
    uint32_t index[CH_KEYS_MAX];
    uint32_t indexes = 0u, count = 0u;
    for (uint32_t i = 0u; i < dict->entryCount; i++) {
        const uint32_t atom = entries[i].atom;
        if (atom == CH_DICT_DEAD_ATOM || (entries[i].attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, atom);
        if (kind == CH_NAME_HELPER) return 0;
        if (kind != CH_NAME_INDEX) continue;
        const ChAtomMeta *m = &vm->atomStore->metas[atom];
        const uint32_t value = ch_name_index(vm->atomStore->bytes + m->off, CH_ATOM_LEN(m));
        uint32_t at = indexes++;
        for (; at > 0u && index[at - 1u] > value; at--) {
            index[at] = index[at - 1u];
            list->entry[at] = list->entry[at - 1u];
        }
        index[at] = value;
        list->entry[at] = (uint16_t)i;
    }
    count = indexes;
    for (uint32_t i = 0u; i < dict->entryCount; i++) {
        const uint32_t atom = entries[i].atom;
        if (atom == CH_DICT_DEAD_ATOM || (entries[i].attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, atom);
        if (kind == CH_NAME_PLAIN || kind == CH_NAME_PROTO) list->entry[count++] = (uint16_t)i;
    }
    list->count = count;
    list->inOrder = 0;
    return 1;
}

static inline int ch_list_keys_any(const ChVmState *vm, uint32_t shapeId, const ChDictShape *dict, ChKeyList *list) {
    if (dict != NULL) return ch_list_keys_dict(vm, dict, list);
    return ch_list_keys(vm, shapeId, list);
}

/* Makes the array of the keys of a shape, and keeps it in objectKeysCache. Returns 0 when Swift must do it. */
static CH_NOINLINE uint32_t ch_make_keys(ChVmState *vm, uint32_t shapeId, const ChDictShape *dict) {
    ChKeyList list;
    if (!ch_list_keys_any(vm, shapeId, dict, &list)) return 0u;
    const ChShapeDesc *shape = dict == NULL ? ch_shape_at(vm->shapeStore, shapeId) : NULL;
    size_t bytes = ch_list_bytes(list.count);
    for (uint32_t k = 0; k < list.count; k++) {
        const uint32_t atom = dict != NULL ? dict->entries[list.entry[k]].atom : ch_key_entry(vm, shape, &list, k).atom;
        bytes += ch_name_bytes(vm->atomStore, atom);
    }
    uint32_t at = ch_take(vm, bytes);
    if (at == 0u) return 0u;
    uint32_t *slots;
    const uint32_t keys = ch_put_list(vm, at, list.count, &slots);
    vm->cageBase[keys + offsetof(ChCellHeader, flags)] |= CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE;
    at += (uint32_t)ch_list_bytes(list.count);
    for (uint32_t k = 0; k < list.count; k++) {
        const uint32_t atom = dict != NULL ? dict->entries[list.entry[k]].atom : ch_key_entry(vm, shape, &list, k).atom;
        slots[k] = at | CH_STAG_STRING;
        at += (uint32_t)ch_put_name(vm, at, atom);
    }
    vm->objectKeysCache[CH_OBJECT_KEYS_INDEX(shapeId)] = (ChObjectKeysCacheEntry){shapeId, keys};
    return keys;
}

static inline const uint32_t *ch_list_slots(const ChVmState *vm, uint32_t array, uint32_t *count) {
    ChArrayCell cell;
    memcpy(&cell, vm->cageBase + array, sizeof(cell));
    *count = cell.header.extra;
    return (const uint32_t *)(vm->cageBase + cell.storage + sizeof(ChSmallValueArrayCell));
}

int ch_object_keys(ChVmState *vm, uint64_t obj, uint64_t *out) {
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    if (vm->gcStress != 0u || vm->arrayProto == 0u || !ch_plain_or_dict_object(vm, obj, &o, &dict) || o.off == vm->globalObj) return 0;
    uint32_t keys = ch_cached_keys(vm, o.cell.header.extra);
    if (keys == 0u) keys = ch_make_keys(vm, o.cell.header.extra, dict);
    if (keys == 0u) return 0;
    uint32_t count, *slots;
    const uint32_t *from = ch_list_slots(vm, keys, &count);
    const uint32_t off = ch_take(vm, ch_list_bytes(count));
    if (off == 0u) return 0;
    *out = CH_PTAG_OBJECT | (uint64_t)ch_put_list(vm, off, count, &slots);
    if (count > 0u) memcpy(slots, from, (size_t)count * 4u);
    return 1;
}

int ch_object_values(ChVmState *vm, uint64_t obj, uint64_t *out) {
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    ChKeyList list;
    if (vm->gcStress != 0u || vm->arrayProto == 0u || !ch_plain_or_dict_object(vm, obj, &o, &dict) || o.off == vm->globalObj ||
        !ch_list_keys_any(vm, o.cell.header.extra, dict, &list)) {
        return 0;
    }
    uint8_t *const cage = vm->cageBase;
    const uint32_t savedNursery = vm->nurseryPtr;
    const uint32_t off = ch_take(vm, ch_list_bytes(list.count));
    if (off == 0u) return 0;
    uint32_t *slots;
    const uint32_t array = ch_put_list(vm, off, list.count, &slots);
    int copied = !list.inOrder || ch_copy_slots(cage, slots, &o, list.count);
    for (uint32_t k = 0; copied && !list.inOrder && k < list.count; k++) {
        const uint32_t slot = dict != NULL ? dict->entries[list.entry[k]].slot : ch_key_entry(vm, o.shape, &list, k).slot;
        slots[k] = ch_plain_slot(cage, &o, slot);
        copied = !ch_sv_is_special(cage, slots[k]);
        ch_unshare_boxed_double(cage, slots[k]);
    }
    if (!copied) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    *out = CH_PTAG_OBJECT | (uint64_t)array;
    return 1;
}

/* An array with a key and a value. */
typedef struct {
    ChSmallValueArrayCell storage;
    uint32_t key;
    uint32_t value;
    ChArrayCell array;
} ChKeyValuePair;
_Static_assert(sizeof(ChKeyValuePair) == 40u && offsetof(ChKeyValuePair, key) == 16u && offsetof(ChKeyValuePair, array) == 24u &&
               offsetof(ChArrayCell, storage) == 8u, "ch_object_entries writes a pair as 5 words");

int ch_object_entries(ChVmState *vm, uint64_t obj, uint64_t *out) {
    ChPlainObject o;
    const ChDictShape *dict = NULL;
    ChKeyList list;
    if (vm->gcStress != 0u || vm->arrayProto == 0u || !ch_plain_or_dict_object(vm, obj, &o, &dict) || o.off == vm->globalObj ||
        !ch_list_keys_any(vm, o.cell.header.extra, dict, &list)) {
        return 0;
    }
    uint8_t *const cage = vm->cageBase;
    uint32_t keys = ch_cached_keys(vm, o.cell.header.extra);
    if (keys == 0u) keys = ch_make_keys(vm, o.cell.header.extra, dict);
    if (keys == 0u) return 0;
    const uint32_t n = list.count, savedNursery = vm->nurseryPtr;
    uint32_t count, *slots;
    const uint32_t *names = ch_list_slots(vm, keys, &count);
    const uint32_t off = ch_take(vm, ch_list_bytes(n) + (size_t)n * sizeof(ChKeyValuePair));
    if (off == 0u || count != n) return 0;
    const uint32_t result = ch_put_list(vm, off, n, &slots), pairs = off + (uint32_t)ch_list_bytes(n);
    const ChKeyValuePair pair = {
        { { CH_CELL_SV_ARRAY, vm->allocFlags, 0u, 2u }, 2u, 0u }, 0u, 0u,
        { { CH_CELL_ARRAY, vm->allocFlags, CH_ELEM_PACKED_SV, 2u }, 0u, vm->arrayProto },
    };
    uint64_t words[sizeof(pair) / 8u]; /* 8 bytes at a time: the loads and stores below do not overlap in part */
    memcpy(words, &pair, sizeof(pair));
    /* `slots` has the values first, and then the pairs. */
    int copied = !list.inOrder || ch_copy_slots(cage, slots, &o, n);
    for (uint32_t k = 0; copied && k < n; k++) {
        if (!list.inOrder) {
            const uint32_t slot = dict != NULL ? dict->entries[list.entry[k]].slot : ch_key_entry(vm, o.shape, &list, k).slot;
            slots[k] = ch_plain_slot(cage, &o, slot);
            copied = !ch_sv_is_special(cage, slots[k]);
            ch_unshare_boxed_double(cage, slots[k]);
        }
        const uint32_t at = pairs + k * (uint32_t)sizeof(pair);
        const uint64_t keyValue = (uint64_t)names[k] | (uint64_t)slots[k] << 32, storage = words[4] | at;
        memcpy(cage + at, &words[0], 8);
        memcpy(cage + at + 8u, &words[1], 8);
        memcpy(cage + at + 16u, &keyValue, 8);
        memcpy(cage + at + 24u, &words[3], 8);
        memcpy(cage + at + 32u, &storage, 8);
        slots[k] = (at + (uint32_t)offsetof(ChKeyValuePair, array)) | CH_STAG_OBJECT;
    }
    if (!copied) {
        vm->nurseryPtr = savedNursery;
        return 0;
    }
    *out = CH_PTAG_OBJECT | (uint64_t)result;
    return 1;
}

/* ---- for...in ---- */

static int ch_shape_has_enumerable_name(const ChVmState *vm, const ChShapeDesc *shape) {
    const ChPropEntry *entries = ch_prop_entries(vm->shapeStore, shape->table);
    for (uint32_t i = 0; i < shape->tableCount; i++) {
        if ((entries[i].attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        const uint32_t kind = ch_name_kind(vm->atomStore, entries[i].atom);
        if (kind != CH_NAME_SYMBOL && kind != CH_NAME_INTERNAL) return 1;
    }
    return 0;
}

int ch_object_for_in_keys_cold(ChVmState *vm, uint64_t obj, uint64_t *out) {
    ChPlainObject o, p;
    if (vm->gcStress != 0u || vm->arrayProto == 0u || !ch_plain_object(vm, obj, &o) || o.off == vm->globalObj) return 0;
    ChForInCacheEntry e = {o.cell.header.extra, 0u, 0u, {0u}, {0u}};
    /* Swift handles the keys of prototypes. */
    for (uint32_t proto = o.cell.proto; proto != 0u; proto = p.cell.proto) {
        if (e.depth == CH_FOR_IN_MAX_DEPTH || proto == vm->globalObj || !ch_plain_object_at(vm, proto, &p)) return 0;
        if (p.cell.header.extra != vm->pristineObjectProtoShape && ch_shape_has_enumerable_name(vm, p.shape)) return 0;
        e.protos[e.depth] = proto;
        e.protoShapes[e.depth++] = p.cell.header.extra;
    }
    e.keys = ch_cached_keys(vm, e.shape);
    if (e.keys == 0u) e.keys = ch_make_keys(vm, e.shape, NULL);
    if (e.keys == 0u) return 0;
    if ((e.shape & CH_FOR_IN_ARRAY_LEN_BIT) == 0u) vm->forInCache[CH_FOR_IN_CACHE_INDEX(e.shape, o.cell.proto)] = e;
    *out = CH_PTAG_OBJECT | (uint64_t)e.keys;
    return 1;
}

/* ---- Property holders ---- */

/* Whether the property holder at `holder` has a property with this name. 1 also for a dictionary shape, which only
 * Swift can read. */
int ch_prop_holder_may_have(const ChVmState *vm, uint32_t holder, uint32_t atom) {
    ChCellHeader header;
    memcpy(&header, vm->cageBase + holder, sizeof(header));
    const ChShapeDesc *shape = ch_shape_desc(vm->shapeStore, header.extra);
    return shape == NULL || ch_shape_find(vm->shapeStore, shape, atom) != NULL;
}

/* ---- C 2-entry UTF-16 decode cache and non-ASCII string indexing ---- */
// @ref LLP 0001#string-utf-16-decode-cache -- keys are raw cage offsets; cleared on every GC and snapshot reset

#define CH_UTF16_CACHE_MIN_BYTES 64u

void ch_utf16_cache_clear(ChVmState *vm) {
    vm->utf16CacheKey[0] = 0u;
    vm->utf16CacheKey[1] = 0u;
    vm->utf16CacheLen[0] = 0u;
    vm->utf16CacheLen[1] = 0u;
}

void ch_utf16_cache_free(ChVmState *vm) {
    free(vm->utf16CacheBuf[0]);
    free(vm->utf16CacheBuf[1]);
    vm->utf16CacheBuf[0] = NULL;
    vm->utf16CacheBuf[1] = NULL;
    vm->utf16CacheKey[0] = 0u;
    vm->utf16CacheKey[1] = 0u;
    vm->utf16CacheLen[0] = 0u;
    vm->utf16CacheLen[1] = 0u;
    vm->utf16CacheCap[0] = 0u;
    vm->utf16CacheCap[1] = 0u;
}

static inline int ch_string_bytes_span(
    const uint8_t *cage, uint64_t strVal, const uint8_t **outBytes, uint32_t *outLen, uint8_t *outFlags
) {
    if (!ch_is_string(strVal)) return 0;
    const uint32_t off = ch_as_ptr(strVal);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *outBytes = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        const uint8_t *ptr = NULL;
        memcpy(&ptr, cage + off + offsetof(ChStringExternalCell, ptr), sizeof(ptr));
        if (ptr == NULL && hdr.extra > 0u) return 0;
        *outBytes = ptr;
    } else {
        return 0;
    }
    *outLen = hdr.extra;
    *outFlags = hdr.flags;
    return 1;
}

static const uint16_t *ch_utf16_cache_get_or_decode(
    ChVmState *vm, uint64_t strVal, const uint8_t *bytes, uint32_t byteLen, uint32_t *outLen
) {
    if (vm->utf16CacheKey[0] == strVal && vm->utf16CacheBuf[0] != NULL) {
        *outLen = vm->utf16CacheLen[0];
        return vm->utf16CacheBuf[0];
    }
    if (vm->utf16CacheKey[1] == strVal && vm->utf16CacheBuf[1] != NULL) {
        const uint64_t k = vm->utf16CacheKey[1];
        uint16_t *const b = vm->utf16CacheBuf[1];
        const uint32_t l = vm->utf16CacheLen[1];
        const uint32_t c = vm->utf16CacheCap[1];
        vm->utf16CacheKey[1] = vm->utf16CacheKey[0];
        vm->utf16CacheBuf[1] = vm->utf16CacheBuf[0];
        vm->utf16CacheLen[1] = vm->utf16CacheLen[0];
        vm->utf16CacheCap[1] = vm->utf16CacheCap[0];
        vm->utf16CacheKey[0] = k;
        vm->utf16CacheBuf[0] = b;
        vm->utf16CacheLen[0] = l;
        vm->utf16CacheCap[0] = c;
        *outLen = l;
        return b;
    }
    /* Evict slot 1 and reuse its backing buffer as the new slot 0. */
    uint16_t *buf = vm->utf16CacheBuf[1];
    uint32_t cap = vm->utf16CacheCap[1];
    vm->utf16CacheKey[1] = vm->utf16CacheKey[0];
    vm->utf16CacheBuf[1] = vm->utf16CacheBuf[0];
    vm->utf16CacheLen[1] = vm->utf16CacheLen[0];
    vm->utf16CacheCap[1] = vm->utf16CacheCap[0];
    vm->utf16CacheKey[0] = 0u;
    vm->utf16CacheBuf[0] = buf;
    vm->utf16CacheLen[0] = 0u;
    vm->utf16CacheCap[0] = cap;
    if (cap < byteLen) {
        uint32_t newCap = byteLen < 128u ? 128u : byteLen;
        uint16_t *grown = (uint16_t *)realloc(buf, (size_t)newCap * sizeof(uint16_t));
        if (grown == NULL) return NULL;
        buf = grown;
        cap = newCap;
        vm->utf16CacheBuf[0] = buf;
        vm->utf16CacheCap[0] = cap;
    }
    const uint32_t uLen = (uint32_t)ch_wtf8_to_utf16(bytes, byteLen, buf);
    vm->utf16CacheKey[0] = strVal;
    vm->utf16CacheLen[0] = uLen;
    *outLen = uLen;
    return buf;
}

int ch_string_utf16_cached(ChVmState *vm, uint64_t strVal, const uint16_t **outPtr, uint32_t *outLen) {
    if (strVal != 0u) {
        if (vm->utf16CacheKey[0] == strVal && vm->utf16CacheBuf[0] != NULL) {
            *outPtr = vm->utf16CacheBuf[0];
            *outLen = vm->utf16CacheLen[0];
            return 1;
        }
        if (vm->utf16CacheKey[1] == strVal && vm->utf16CacheBuf[1] != NULL) {
            const uint16_t *p = ch_utf16_cache_get_or_decode(vm, strVal, NULL, 0u, outLen);
            *outPtr = p;
            return p != NULL;
        }
    }
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_string_bytes_span(vm->cageBase, strVal, &bytes, &byteLen, &flags)) return 0;
    if (byteLen < CH_UTF16_CACHE_MIN_BYTES) return 0;
    const uint16_t *p = ch_utf16_cache_get_or_decode(vm, strVal, bytes, byteLen, outLen);
    if (p == NULL) return 0;
    *outPtr = p;
    return 1;
}

static inline int ch_alloc_empty_str_c(ChVmState *vm, uint64_t *outVal) {
    const uint32_t off = ch_take(vm, sizeof(ChStringInlineCell));
    if (off == 0u) return 0;
    const ChStringInlineCell cell = {
        { CH_CELL_STRING_INLINE, (uint8_t)(vm->allocFlags | CH_FLAG_ASCII), 0u, 0u }, 0u, 0u
    };
    memcpy(vm->cageBase + off, &cell, sizeof(cell));
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

static inline int ch_alloc_utf16_unit_str(ChVmState *vm, uint16_t u, uint64_t *outVal) {
    if (u < 128u) {
        if (vm->asciiCharStrings != NULL) {
            const uint64_t cached = vm->asciiCharStrings[u];
            if (cached != 0u) {
                *outVal = cached;
                return 1;
            }
        }
        return 0;
    }
    uint8_t tmp[8] = { 0 };
    uint32_t bLen;
    if (u < 0x800u) {
        tmp[0] = (uint8_t)(0xC0u | (u >> 6));
        tmp[1] = (uint8_t)(0x80u | (u & 0x3Fu));
        bLen = 2u;
    } else {
        tmp[0] = (uint8_t)(0xE0u | (u >> 12));
        tmp[1] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
        tmp[2] = (uint8_t)(0x80u | (u & 0x3Fu));
        bLen = 3u;
    }
    const size_t totalBytes = (sizeof(ChStringInlineCell) + 8u);
    const uint32_t off = ch_take(vm, totalBytes);
    if (off == 0u) return 0;
    const ChStringInlineCell cell = {
        { CH_CELL_STRING_INLINE, vm->allocFlags, 0u, bLen }, 0u, 1u
    };
    uint8_t *const dst = vm->cageBase + off;
    memcpy(dst, &cell, sizeof(cell));
    memcpy(dst + sizeof(cell), tmp, 8u);
    *outVal = CH_PTAG_STRING | (uint64_t)off;
    return 1;
}

int ch_string_char_code_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, uint64_t *outVal) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_string_bytes_span(vm->cageBase, strVal, &bytes, &byteLen, &flags)) return 0;
    double d = 0.0;
    if (posVal != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(posVal)) return 0;
        d = ch_u64_to_f64(posVal);
    }
    const double t = isnan(d) ? 0.0 : trunc(d);
    if (!(t >= 0.0 && t < (double)byteLen)) {
        *outVal = ch_f64_to_u64(NAN);
        return 1;
    }
    const uint32_t idx = (uint32_t)t;
    if ((flags & CH_FLAG_ASCII) != 0u) {
        *outVal = ch_f64_to_u64_nonan((double)bytes[idx]);
        return 1;
    }
    if (byteLen < CH_UTF16_CACHE_MIN_BYTES) {
        uint16_t stackUnits[CH_UTF16_CACHE_MIN_BYTES];
        const uint32_t uLen = (uint32_t)ch_wtf8_to_utf16(bytes, byteLen, stackUnits);
        *outVal = idx < uLen ? ch_f64_to_u64_nonan((double)stackUnits[idx]) : ch_f64_to_u64(NAN);
        return 1;
    }
    uint32_t uLen = 0u;
    const uint16_t *units = ch_utf16_cache_get_or_decode(vm, strVal, bytes, byteLen, &uLen);
    if (units == NULL) return 0;
    *outVal = idx < uLen ? ch_f64_to_u64_nonan((double)units[idx]) : ch_f64_to_u64(NAN);
    return 1;
}

int ch_string_char_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, int exactIndexOnly, uint64_t *outVal) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_string_bytes_span(vm->cageBase, strVal, &bytes, &byteLen, &flags)) return 0;
    uint32_t idx = 0u;
    if (exactIndexOnly) {
        if (!ch_is_number(posVal)) return 0;
        const double d = ch_u64_to_f64(posVal);
        if (!(d >= 0.0 && d < (double)byteLen)) return 0;
        idx = (uint32_t)d;
        if ((double)idx != d) return 0;
    } else {
        double d = 0.0;
        if (posVal != CH_ETAG_UNDEFINED) {
            if (!ch_is_number(posVal)) return 0;
            d = ch_u64_to_f64(posVal);
        }
        const double t = isnan(d) ? 0.0 : trunc(d);
        if (!(t >= 0.0 && t < (double)byteLen)) {
            return ch_alloc_empty_str_c(vm, outVal);
        }
        idx = (uint32_t)t;
    }
    if ((flags & CH_FLAG_ASCII) != 0u) {
        return ch_alloc_utf16_unit_str(vm, (uint16_t)bytes[idx], outVal);
    }
    uint16_t unit = 0u;
    if (byteLen < CH_UTF16_CACHE_MIN_BYTES) {
        uint16_t stackUnits[CH_UTF16_CACHE_MIN_BYTES];
        const uint32_t uLen = (uint32_t)ch_wtf8_to_utf16(bytes, byteLen, stackUnits);
        if (idx >= uLen) return exactIndexOnly ? 0 : ch_alloc_empty_str_c(vm, outVal);
        unit = stackUnits[idx];
    } else {
        uint32_t uLen = 0u;
        const uint16_t *units = ch_utf16_cache_get_or_decode(vm, strVal, bytes, byteLen, &uLen);
        if (units == NULL) return 0;
        if (idx >= uLen) return exactIndexOnly ? 0 : ch_alloc_empty_str_c(vm, outVal);
        unit = units[idx];
    }
    return ch_alloc_utf16_unit_str(vm, unit, outVal);
}

int ch_string_at_c(ChVmState *vm, uint64_t strVal, uint64_t posVal, uint64_t *outVal) {
    const uint8_t *bytes = NULL;
    uint32_t byteLen = 0u;
    uint8_t flags = 0u;
    if (!ch_string_bytes_span(vm->cageBase, strVal, &bytes, &byteLen, &flags)) return 0;
    double d = 0.0;
    if (posVal != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(posVal)) return 0;
        d = ch_u64_to_f64(posVal);
    }
    if ((flags & CH_FLAG_ASCII) != 0u) {
        int64_t rel = 0;
        if (d == d) {
            if (!isfinite(d) || d >= (double)byteLen || d < -(double)byteLen - 1.0) {
                *outVal = CH_ETAG_UNDEFINED;
                return 1;
            }
            rel = (int64_t)trunc(d);
        }
        const int64_t k = rel >= 0 ? rel : (int64_t)byteLen + rel;
        if (k < 0 || k >= (int64_t)byteLen) {
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
        return ch_alloc_utf16_unit_str(vm, (uint16_t)bytes[k], outVal);
    }
    uint16_t stackUnits[CH_UTF16_CACHE_MIN_BYTES];
    const uint16_t *units = NULL;
    uint32_t uLen = 0u;
    if (byteLen < CH_UTF16_CACHE_MIN_BYTES) {
        uLen = (uint32_t)ch_wtf8_to_utf16(bytes, byteLen, stackUnits);
        units = stackUnits;
    } else {
        units = ch_utf16_cache_get_or_decode(vm, strVal, bytes, byteLen, &uLen);
        if (units == NULL) return 0;
    }
    int64_t rel = 0;
    if (d == d) {
        if (!isfinite(d) || d >= (double)uLen || d < -(double)uLen - 1.0) {
            *outVal = CH_ETAG_UNDEFINED;
            return 1;
        }
        rel = (int64_t)trunc(d);
    }
    const int64_t k = rel >= 0 ? rel : (int64_t)uLen + rel;
    if (k < 0 || k >= (int64_t)uLen) {
        *outVal = CH_ETAG_UNDEFINED;
        return 1;
    }
    return ch_alloc_utf16_unit_str(vm, units[k], outVal);
}

/* ---- JSI batched object creation and property installation fast paths ---- */

#define CH_BATCH_STACK_MAX 128u
#define CH_BATCH_MAX_INLINE_CAP 64u

uint32_t ch_shape_add_batch_jsi(
    ChShapeStore *store,
    uint32_t startShape,
    uint16_t inlineCap,
    const ChJsiPropSpec *specs,
    uint32_t specCount,
    uint32_t *outFirstSlot
) {
    if (specs == NULL || specCount == 0u) {
        return ch_shape_add_batch(store, startShape, inlineCap, NULL, 0u, outFirstSlot);
    }
    ChBatchShapeEntry stackBuf[CH_BATCH_STACK_MAX];
    ChBatchShapeEntry *entries = stackBuf;
    uint32_t eagerCount = 0u;
    if (specCount > CH_BATCH_STACK_MAX) {
        entries = (ChBatchShapeEntry *)malloc((size_t)specCount * sizeof(ChBatchShapeEntry));
        if (entries == NULL) return CH_SHAPE_NONE;
    }
    for (uint32_t i = 0u; i < specCount; i++) {
        const uint8_t kind = specs[i].kind;
        if (kind == (uint8_t)CH_JSI_PROP_LAZY) continue;
        const uint8_t isAcc = (kind == (uint8_t)CH_JSI_PROP_ACCESSOR) ? 1u : 0u;
        const uint8_t attrBits = isAcc ? (uint8_t)(specs[i].attrs & 0x06u) : (uint8_t)(specs[i].attrs & 0x07u);
        entries[eagerCount++] = (ChBatchShapeEntry){ specs[i].atomId, attrBits, isAcc, 0u };
    }
    const uint32_t target = ch_shape_add_batch(store, startShape, inlineCap, entries, eagerCount, outFirstSlot);
    if (entries != stackBuf) free(entries);
    return target;
}

int ch_jsi_create_object_with_values(
    ChVmState *vm,
    uint64_t protoRaw,
    const ChJsiPropSpec *specs,
    uint32_t count,
    uint64_t *outObj
) {
    if (__builtin_expect(vm->hostCallFastEnabled == 0u || vm->gcStress != 0u || vm->padFast != 1u ||
                         count > CH_BATCH_STACK_MAX, 0)) {
        return 0;
    }
    uint32_t protoOff = 0u;
    int protoIsClosure = 0;
    if (protoRaw == CH_ETAG_UNDEFINED) {
        protoOff = vm->objectProto;
        if (__builtin_expect(protoOff == 0u, 0)) return 0;
    } else if (protoRaw == CH_ETAG_NULL) {
        protoOff = 0u;
    } else if (ch_is_object(protoRaw)) {
        protoOff = ch_as_ptr(protoRaw);
        if (__builtin_expect(protoOff == 0u, 0)) return 0;
    } else if (ch_is_closure(protoRaw)) {
        protoOff = ch_as_ptr(protoRaw);
        if (__builtin_expect(protoOff == 0u, 0)) return 0;
        protoIsClosure = 1;
    } else {
        return 0;
    }

    ChBatchShapeEntry entries[CH_BATCH_STACK_MAX];
    uint32_t packedSv[CH_BATCH_STACK_MAX];
    uint32_t boxedNeeded = 0u;
    for (uint32_t i = 0u; i < count; i++) {
        if (__builtin_expect(specs[i].kind != (uint8_t)CH_JSI_PROP_VALUE, 0)) return 0;
        entries[i] = (ChBatchShapeEntry){ specs[i].atomId, (uint8_t)(specs[i].attrs & 0x07u), 0u, 0u };
        uint32_t sv = 0u;
        if (ch_try_pack_sv_noalloc(specs[i].valueRaw, &sv)) {
            packedSv[i] = sv;
        } else if (specs[i].valueRaw < CH_FIRST_TAG_BITS) {
            packedSv[i] = CH_SV_EMPTY;
            boxedNeeded++;
        } else {
            return 0;
        }
    }

    const uint32_t inlineCap = count < 4u ? 4u : (count > CH_BATCH_MAX_INLINE_CAP ? CH_BATCH_MAX_INLINE_CAP : count);
    const uint32_t objBytes = (uint32_t)((sizeof(ChObjectCell) + (size_t)inlineCap * 4u + 7u) & ~(size_t)7u);
    const uint32_t ovfLen = count > inlineCap ? (count - inlineCap) : 0u;
    const uint32_t ovfCap = ovfLen > 0u ? (ovfLen < 8u ? 8u : ovfLen) : 0u;
    const uint32_t ovfBytes = ovfCap > 0u
        ? (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)ovfCap * 4u + 7u) & ~(size_t)7u)
        : 0u;
    const uint32_t boxBytes = boxedNeeded * (uint32_t)((sizeof(ChBoxedDoubleCell) + 7u) & ~(size_t)7u);
    const uint32_t totalBytes = objBytes + ovfBytes + boxBytes;
    const uint32_t cur = vm->nurseryPtr;
    const uint32_t next = cur + totalBytes;
    if (__builtin_expect(next > vm->nurseryEnd || next < cur, 0)) return 0;

    uint32_t firstSlot = 0u;
    const uint32_t targetShape = count > 0u
        ? ch_shape_add_batch(vm->shapeStore, 0u, (uint16_t)inlineCap, entries, count, &firstSlot)
        : 0u;
    if (__builtin_expect(count > 0u && targetShape == CH_SHAPE_NONE, 0)) return 0;

    vm->nurseryPtr = next;
    uint8_t *const cage = vm->cageBase;
    const uint8_t allocFlags = vm->allocFlags;
    const uint32_t objOff = cur;
    const uint32_t ovfOff = ovfCap > 0u ? (cur + objBytes) : 0u;
    uint32_t boxCur = cur + objBytes + ovfBytes;

    ChObjectCell oc = {
        { CH_CELL_OBJECT, allocFlags, (uint16_t)inlineCap, targetShape },
        ovfOff,
        protoOff
    };
    memcpy(cage + objOff, &oc, sizeof(oc));

    if (ovfOff != 0u) {
        ChSmallValueArrayCell sa = {
            { CH_CELL_SV_ARRAY, allocFlags, 0u, ovfCap },
            ovfLen,
            0u
        };
        memcpy(cage + ovfOff, &sa, sizeof(sa));
    }

    const uint32_t inlineWrite = count < inlineCap ? count : inlineCap;
    uint8_t *const inlineSlots = cage + objOff + sizeof(ChObjectCell);
    for (uint32_t i = 0u; i < inlineWrite; i++) {
        uint32_t sv = packedSv[i];
        if (sv == CH_SV_EMPTY) {
            ChCellHeader bh = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | allocFlags), 0u, 0u };
            memcpy(cage + boxCur, &bh, sizeof(bh));
            memcpy(cage + boxCur + 8u, &specs[i].valueRaw, 8u);
            sv = boxCur | CH_STAG_BOXED_DOUBLE;
            boxCur += 16u;
        }
        memcpy(inlineSlots + (size_t)i * 4u, &sv, 4u);
    }
    for (uint32_t i = inlineWrite; i < inlineCap; i++) {
        const uint32_t undef = CH_SV_UNDEFINED;
        memcpy(inlineSlots + (size_t)i * 4u, &undef, 4u);
    }

    if (ovfOff != 0u) {
        uint8_t *const ovfSlots = cage + ovfOff + sizeof(ChSmallValueArrayCell);
        for (uint32_t i = 0u; i < ovfLen; i++) {
            const uint32_t si = inlineCap + i;
            uint32_t sv = packedSv[si];
            if (sv == CH_SV_EMPTY) {
                ChCellHeader bh = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | allocFlags), 0u, 0u };
                memcpy(cage + boxCur, &bh, sizeof(bh));
                memcpy(cage + boxCur + 8u, &specs[si].valueRaw, 8u);
                sv = boxCur | CH_STAG_BOXED_DOUBLE;
                boxCur += 16u;
            }
            memcpy(ovfSlots + (size_t)i * 4u, &sv, 4u);
        }
        for (uint32_t i = ovfLen; i < ovfCap; i++) {
            const uint32_t undef = CH_SV_UNDEFINED;
            memcpy(ovfSlots + (size_t)i * 4u, &undef, 4u);
        }
    }

    if (__builtin_expect((allocFlags & CH_FLAG_OLD_GEN) != 0u, 0)) {
        if (protoOff != 0u) {
            ch_check_write_barrier(vm, objOff, protoOff | (protoIsClosure ? CH_STAG_CLOSURE : CH_STAG_OBJECT));
        }
        if (ovfOff != 0u) {
            ch_check_write_barrier(vm, objOff, ovfOff | CH_STAG_OBJECT);
        }
        for (uint32_t i = 0u; i < inlineWrite; i++) {
            uint32_t sv = 0u;
            memcpy(&sv, inlineSlots + (size_t)i * 4u, 4u);
            ch_check_write_barrier(vm, objOff, sv);
        }
        if (ovfOff != 0u) {
            uint8_t *const ovfSlots = cage + ovfOff + sizeof(ChSmallValueArrayCell);
            for (uint32_t i = 0u; i < ovfLen; i++) {
                uint32_t sv = 0u;
                memcpy(&sv, ovfSlots + (size_t)i * 4u, 4u);
                ch_check_write_barrier(vm, ovfOff, sv);
            }
        }
    }

    *outObj = CH_PTAG_OBJECT | (uint64_t)objOff;
    return 1;
}

int ch_jsi_define_value_properties(
    ChVmState *vm,
    uint64_t objRaw,
    const ChJsiPropSpec *specs,
    uint32_t count
) {
    if (__builtin_expect(vm->hostCallFastEnabled == 0u || vm->gcStress != 0u || vm->padFast != 1u ||
                         count > CH_BATCH_STACK_MAX || !ch_is_object(objRaw), 0)) {
        return 0;
    }
    const uint32_t objOff = ch_as_ptr(objRaw);
    if (__builtin_expect(objOff == 0u || objOff == vm->regexpProto, 0)) return 0;

    uint8_t *const cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + objOff, sizeof(oc));
    if (__builtin_expect(oc.header.kind != CH_CELL_OBJECT ||
                         (oc.header.flags & (CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) {
        return 0;
    }
    if (count == 0u) return 1;

    const uint32_t startShape = oc.header.extra;
    const uint32_t inlineCap = oc.header.aux;
    const ChShapeDesc *startDesc = ch_shape_desc(vm->shapeStore, startShape);
    if (__builtin_expect(startDesc == NULL || startDesc->special != 0u ||
                         startDesc->propCount != startDesc->tableCount, 0)) {
        return 0;
    }

    ChBatchShapeEntry entries[CH_BATCH_STACK_MAX];
    uint32_t packedSv[CH_BATCH_STACK_MAX];
    uint32_t boxedNeeded = 0u;
    for (uint32_t i = 0u; i < count; i++) {
        if (__builtin_expect(specs[i].kind != (uint8_t)CH_JSI_PROP_VALUE, 0)) return 0;
        entries[i] = (ChBatchShapeEntry){ specs[i].atomId, (uint8_t)(specs[i].attrs & 0x07u), 0u, 0u };
        uint32_t sv = 0u;
        if (ch_try_pack_sv_noalloc(specs[i].valueRaw, &sv)) {
            packedSv[i] = sv;
        } else if (specs[i].valueRaw < CH_FIRST_TAG_BITS) {
            packedSv[i] = CH_SV_EMPTY;
            boxedNeeded++;
        } else {
            return 0;
        }
    }

    const uint32_t existingCount = startDesc->propCount;
    const uint32_t totalCount = existingCount + count;
    const uint32_t neededOvf = totalCount > inlineCap ? (totalCount - inlineCap) : 0u;
    uint32_t ovfOff = oc.overflow;
    uint32_t oldOvfCap = 0u;
    uint32_t oldOvfLen = 0u;
    if (ovfOff != 0u) {
        ChSmallValueArrayCell oldSa;
        memcpy(&oldSa, cage + ovfOff, sizeof(oldSa));
        oldOvfCap = oldSa.header.extra;
        oldOvfLen = oldSa.len;
    }
    const int needGrowOvf = neededOvf > oldOvfCap;
    const uint32_t newOvfCap = needGrowOvf
        ? ((oldOvfCap * 2u > neededOvf ? oldOvfCap * 2u : neededOvf) < 8u
            ? 8u
            : (oldOvfCap * 2u > neededOvf ? oldOvfCap * 2u : neededOvf))
        : oldOvfCap;
    const uint32_t ovfBytes = needGrowOvf
        ? (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)newOvfCap * 4u + 7u) & ~(size_t)7u)
        : 0u;
    const uint32_t boxBytes = boxedNeeded * (uint32_t)((sizeof(ChBoxedDoubleCell) + 7u) & ~(size_t)7u);
    const uint32_t totalBytes = ovfBytes + boxBytes;
    const uint32_t cur = vm->nurseryPtr;
    const uint32_t next = cur + totalBytes;
    if (__builtin_expect(next > vm->nurseryEnd || next < cur, 0)) return 0;

    uint32_t firstSlot = 0u;
    const uint32_t targetShape = ch_shape_add_batch(
        vm->shapeStore, startShape, (uint16_t)inlineCap, entries, count, &firstSlot
    );
    if (__builtin_expect(targetShape == CH_SHAPE_NONE, 0)) return 0;

    vm->nurseryPtr = next;
    const uint8_t allocFlags = vm->allocFlags;
    uint32_t boxCur = cur + ovfBytes;

    if (needGrowOvf) {
        const uint32_t newOvfOff = cur;
        ChSmallValueArrayCell newSa = {
            { CH_CELL_SV_ARRAY, allocFlags, 0u, newOvfCap },
            neededOvf,
            0u
        };
        memcpy(cage + newOvfOff, &newSa, sizeof(newSa));
        uint8_t *const dstSlots = cage + newOvfOff + sizeof(ChSmallValueArrayCell);
        if (oldOvfLen > 0u) {
            memcpy(dstSlots, cage + ovfOff + sizeof(ChSmallValueArrayCell), (size_t)oldOvfLen * 4u);
            if (__builtin_expect((allocFlags & CH_FLAG_OLD_GEN) != 0u, 0)) {
                for (uint32_t i = 0u; i < oldOvfLen; i++) {
                    uint32_t sv = 0u;
                    memcpy(&sv, dstSlots + (size_t)i * 4u, 4u);
                    ch_check_write_barrier(vm, newOvfOff, sv);
                }
            }
        }
        for (uint32_t i = oldOvfLen; i < newOvfCap; i++) {
            const uint32_t undef = CH_SV_UNDEFINED;
            memcpy(dstSlots + (size_t)i * 4u, &undef, 4u);
        }
        ovfOff = newOvfOff;
        memcpy(cage + objOff + offsetof(ChObjectCell, overflow), &ovfOff, 4u);
        ch_check_write_barrier(vm, objOff, ovfOff | CH_STAG_OBJECT);
    } else if (neededOvf > oldOvfLen && ovfOff != 0u) {
        memcpy(cage + ovfOff + offsetof(ChSmallValueArrayCell, len), &neededOvf, 4u);
    }

    uint8_t *const inlineSlots = cage + objOff + sizeof(ChObjectCell);
    uint8_t *const ovfSlots = ovfOff != 0u ? (cage + ovfOff + sizeof(ChSmallValueArrayCell)) : NULL;
    for (uint32_t i = 0u; i < count; i++) {
        uint32_t sv = packedSv[i];
        if (sv == CH_SV_EMPTY) {
            ChCellHeader bh = { CH_CELL_BOXED_DOUBLE, (uint8_t)(CH_FLAG_BOXED_OWNED | allocFlags), 0u, 0u };
            memcpy(cage + boxCur, &bh, sizeof(bh));
            memcpy(cage + boxCur + 8u, &specs[i].valueRaw, 8u);
            sv = boxCur | CH_STAG_BOXED_DOUBLE;
            boxCur += 16u;
        }
        const uint32_t slot = firstSlot + i;
        if (slot < inlineCap) {
            memcpy(inlineSlots + (size_t)slot * 4u, &sv, 4u);
            ch_check_write_barrier(vm, objOff, sv);
        } else {
            const uint32_t ovfIdx = slot - inlineCap;
            memcpy(ovfSlots + (size_t)ovfIdx * 4u, &sv, 4u);
            ch_check_write_barrier(vm, ovfOff, sv);
        }
    }

    memcpy(cage + objOff + offsetof(ChCellHeader, extra), &targetShape, 4u);
    return 1;
}
