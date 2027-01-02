/*
 * The shared and dictionary shapes of a VM and their properties (ChShapeStore in DispatchABI.h).
 * `ShapeTable` in Swift uses these functions, and C code can read and mutate shapes without a call
 * into Swift.
 */
#ifndef CHAMOIS_SHAPE_STORE_H
#define CHAMOIS_SHAPE_STORE_H

#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

// @ref LLP 0003#shared-property-store -- no pointer into the blocks across a change of the store

ChShapeStore *ch_shape_store_new(void);
void ch_shape_store_free(ChShapeStore *store);
/* Changes the number of shapes and gets the memory for them. The caller then writes the new shapes (a restore). */
void ch_shape_store_set_count(ChShapeStore *store, uint32_t count);
/* Replaces the entries and the tables. `words` has `wordCount` words, and the first one is not used. */
void ch_shape_store_set_properties(ChShapeStore *store, const uint8_t *words, uint64_t wordCount,
                                   const ChPropTable *tables, uint32_t tableCount, const uint32_t *freeRanges);
void ch_shape_store_set_edges(ChShapeStore *store, const ChExtraEdgeEntry *edges, uint32_t cap, uint32_t count);
/* Clears the lazy batch shape transition cache (called on checkpoint rollback / snapshot restore). */
void ch_shape_store_clear_batch_cache(ChShapeStore *store);

/* ---- Tables of properties ---- */

/* A new empty table with room for `capacity` entries. */
uint32_t ch_prop_table_new(ChShapeStore *store, uint32_t capacity);
/* A new table with the first `count` entries of `source` and with room for `extra` entries. The caller can change
 * the entries and append more without an index, and then calls ch_prop_table_index. */
uint32_t ch_prop_table_copy(ChShapeStore *store, uint32_t source, uint32_t count, uint32_t extra);
/* Adds an entry at the end of the table, and to the index. */
void ch_prop_table_append(ChShapeStore *store, uint32_t table, ChPropEntry entry);
/* Makes the index again, if the table needs one. */
void ch_prop_table_index(ChShapeStore *store, uint32_t table);

static inline ChPropEntry *ch_prop_entries(const ChShapeStore *store, uint32_t table) {
    return (ChPropEntry *)(store->words + (size_t)store->tables[table].entries * 8u);
}

/* The index of `atom` in the first `count` entries of the table, or -1. */
static inline int32_t ch_prop_find(const ChShapeStore *store, uint32_t table, uint32_t count, uint32_t atom) {
    const ChPropTable t = store->tables[table];
    const ChPropEntry *e = (const ChPropEntry *)(store->words + (size_t)t.entries * 8u);
    if (t.buckets == 0u) {
        for (uint32_t i = 0; i < count; i++) {
            if (e[i].atom == atom) return (int32_t)i;
        }
        return -1;
    }
    const uint32_t *b = (const uint32_t *)(store->words + (size_t)t.buckets * 8u);
    const uint32_t mask = (1u << t.bucketsLog2) - 1u;
    for (uint32_t h = (atom * CH_PROP_HASH) & mask;; h = (h + 1u) & mask) {
        const uint32_t v = b[h];
        if (v == 0u) return -1;
        if (e[v - 1u].atom == atom) return v <= count ? (int32_t)(v - 1u) : -1;
    }
}

/* ---- Shared shapes ---- */

static inline ChShapeDesc *ch_shape_at(const ChShapeStore *store, uint32_t shapeId) {
    return &store->slabs[shapeId >> CH_SHAPE_SLAB_SHIFT][shapeId & (CH_SHAPE_SLAB_SIZE - 1u)];
}

/* The shape, or NULL for a dictionary shape: such an id is never below `count`. */
static inline const ChShapeDesc *ch_shape_desc(const ChShapeStore *store, uint32_t shapeId) {
    if (__builtin_expect(shapeId >= store->count, 0)) return NULL;
    return ch_shape_at(store, shapeId);
}

/* The property of a shared shape, or NULL. The pointer is valid until the next change of the store. */
static inline const ChPropEntry *ch_shape_find(const ChShapeStore *store, const ChShapeDesc *shape, uint32_t atom) {
    const int32_t i = ch_prop_find(store, shape->table, shape->tableCount, atom);
    return i < 0 ? NULL : ch_prop_entries(store, shape->table) + i;
}

/* ---- Dictionary shapes ---- */

/* Returns the live dictionary shape for `shapeId`, or NULL. */
static inline ChDictShape *ch_shape_dict(const ChShapeStore *store, uint32_t shapeId) {
    if (__builtin_expect(store->dictSlots == NULL || !CH_SHAPE_IS_DICT(shapeId), 0)) return NULL;
    ChDictShape *d = store->dictSlots[shapeId & (store->dictSlotCap - 1u)];
    if (__builtin_expect(d != NULL && (d->id == shapeId || d->prevId == shapeId), 1)) return d;
    return NULL;
}

/* Finds `atom` in a dictionary shape, or NULL. */
static inline const ChDictEntry *ch_dict_find(const ChDictShape *d, uint32_t atom) {
    const uint32_t mask = d->bucketCap - 1u;
    const uint32_t *b = d->buckets;
    const ChDictEntry *e = d->entries;
    for (uint32_t h = (atom * CH_PROP_HASH) & mask;; h = (h + 1u) & mask) {
        const uint32_t v = b[h];
        if (v == 0u) return NULL;
        if (e[v - 1u].atom == atom) return &e[v - 1u];
    }
}

/* Marks a dictionary shape live during major GC / incremental marking (zero Swift callback). */
static inline void ch_shape_dict_mark_live(ChShapeStore *store, uint32_t shapeId) {
    if (__builtin_expect(store == NULL || store->dictSlots == NULL, 0)) return;
    ChDictShape *d = store->dictSlots[shapeId & (store->dictSlotCap - 1u)];
    if (__builtin_expect(d != NULL && (d->id == shapeId || d->prevId == shapeId), 1)) {
        d->marked = 1u;
    }
}

/* Unified own-property lookup across shared and dictionary shapes (returns 1 if found, 0 if absent). */
static inline int ch_shape_find_any(
    const ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t *outSlot, uint8_t *outAttrs
) {
    const ChShapeDesc *s = ch_shape_desc(store, shapeId);
    if (__builtin_expect(s != NULL, 1)) {
        const ChPropEntry *e = ch_shape_find(store, s, atom);
        if (e == NULL) return 0;
        *outSlot = e->slot;
        *outAttrs = e->attrs;
        return 1;
    }
    const ChDictShape *d = ch_shape_dict(store, shapeId);
    if (d == NULL) return 0;
    const ChDictEntry *de = ch_dict_find(d, atom);
    if (de == NULL) return 0;
    *outSlot = de->slot;
    *outAttrs = de->attrs;
    return 1;
}

/* Adds a shape. Returns its id. */
uint32_t ch_shape_append(ChShapeStore *store, ChShapeDesc shape);

/* The kinds of transitions, and the tag that a transition has together with its atom. */
#define CH_SHAPE_ADD       0u
#define CH_SHAPE_SET_ATTRS 1u
#define CH_SHAPE_DELETE    2u
#define CH_SHAPE_LITERAL   3u /* from shape 0 to the shape of a large literal: the atom is a hash of all names */
static inline uint8_t ch_shape_edge_tag(uint32_t kind, uint32_t attrs, int accessor, int overflow) {
    return (uint8_t)(kind | ((attrs & 7u) << 2) | (accessor ? 0x20u : 0u) | (overflow ? 0x40u : 0u));
}

static inline uint32_t ch_shape_edge_hash(uint32_t shapeId, uint32_t atom, uint8_t tag) {
    const uint64_t k = ((uint64_t)shapeId * 0x9E3779B97F4A7C15ull)
        ^ ((uint64_t)atom * 0xBF58476D1CE4E5B9ull)
        ^ ((uint64_t)tag * 0x94D049BB133111EBull);
    return (uint32_t)(k ^ (k >> 32));
}

/* The shape that the transition leads to, or CH_SHAPE_NONE. */
static inline uint32_t ch_shape_edge(const ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint8_t tag) {
    const ChShapeDesc *s = ch_shape_at(store, shapeId);
    if (s->firstEdgeAtom == atom && (s->firstEdgeMeta & 0x7fu) == tag) return s->firstEdgeTarget;
    if ((s->firstEdgeMeta & 0x80u) == 0u || store->extraEdges == NULL) return CH_SHAPE_NONE;
    const uint32_t mask = store->extraEdgeCap - 1u;
    for (uint32_t h = ch_shape_edge_hash(shapeId, atom, tag) & mask;; h = (h + 1u) & mask) {
        const ChExtraEdgeEntry *e = &store->extraEdges[h];
        if (e->shape == CH_SHAPE_NONE) return CH_SHAPE_NONE;
        if (e->shape == shapeId && e->atom == atom && e->tag == tag) return e->target;
    }
}

void ch_shape_record_edge(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint8_t tag, uint32_t target);

/* Adds a shape with one more property. The caller knows that the shape does not have the property, that it has less
 * than CH_SHAPE_MAX_SLOTS slots, and that the transition does not exist. With `unique`, no transition leads to the
 * new shape. */
// @ref LLP 0003#inline-slot-invariance -- `tag` has the overflow bit when the new slot is not inline
uint32_t ch_shape_add_property(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t attrs, uint8_t tag, int unique);

/* The shape for an object that gets a property that its shape does not have. `inlineCap` is the number of inline slots
 * of the object (ChCellHeader.aux). Adds the shape when it does not exist. Returns CH_SHAPE_NONE when the object must
 * get a dictionary shape. */
static inline uint32_t ch_shape_with_property(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t attrs,
                                              int accessor, uint32_t inlineCap) {
    const uint32_t slot = ch_shape_at(store, shapeId)->propCount;
    const uint8_t tag = ch_shape_edge_tag(CH_SHAPE_ADD, attrs, accessor, slot >= inlineCap);
    const uint32_t target = ch_shape_edge(store, shapeId, atom, tag);
    if (target != CH_SHAPE_NONE || slot >= CH_SHAPE_MAX_SLOTS) return target;
    return ch_shape_add_property(store, shapeId, atom, attrs, tag, 0);
}

/* The shape of a large object literal: a new object that gets the properties `atoms[0 ..< count]` in this order, with
 * default attributes. Unlike `count` calls of ch_shape_with_property, it adds one shape. Two literals with the same
 * names get the same shape. Returns CH_SHAPE_NONE when an atom occurs two times or `count` is too large. */
// @ref LLP 0003#shapes-of-large-literals -- literals of the same names must share the shape
uint32_t ch_shape_of_literal(ChShapeStore *store, const uint32_t *atoms, uint32_t count, uint32_t inlineCap);

/* Single-shot batch shape transition with lazy 512-slot cache (`LLP 0003#batch-shape-transitions`).
 * Returns target shape id and sets `*outFirstSlot`, or returns CH_SHAPE_NONE on fallback (dictionary shape,
 * deleted holes, slot limit exceeded, or duplicate/existing atom). */
uint32_t ch_shape_add_batch(
    ChShapeStore *store,
    uint32_t startShape,
    uint16_t inlineCap,
    const ChBatchShapeEntry *entries,
    uint32_t addCount,
    uint32_t *outFirstSlot
);

/* Updates attribute flags of an existing property (shared or dictionary shape). */
uint32_t ch_shape_set_attrs(
    ChShapeStore *store,
    uint32_t shapeId,
    uint32_t atom,
    uint32_t attrs,
    int accessor,
    int kindChanged
);

/* Deletes an existing property (shared or dictionary shape), keeping remaining slots valid. */
uint32_t ch_shape_delete_property(ChShapeStore *store, uint32_t shapeId, uint32_t atom);

/* ---- Dictionary shape lifecycle & mutations ---- */

uint32_t ch_shape_make_dict(ChShapeStore *store, uint32_t shapeId);
uint32_t ch_shape_dict_add(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t attrs, uint32_t *outSlot);
uint32_t ch_shape_dict_add_from_shared(ChShapeStore *store, uint32_t sharedShapeId, uint32_t atom, uint32_t attrs, uint32_t *outSlot);
void ch_shape_dict_begin_sweep(ChShapeStore *store);
void ch_shape_dict_cancel_sweep(ChShapeStore *store);
uint32_t ch_shape_dict_sweep_unmarked(ChShapeStore *store);
void ch_shape_dict_pin(ChShapeStore *store, uint32_t shapeId);
void ch_shape_dict_unpin(ChShapeStore *store, uint32_t toCount);
void ch_shape_dict_foreach(const ChShapeStore *store, void (*fn)(void *ctx, const ChDictShape *d), void *ctx);
void ch_shape_dict_restore_begin(ChShapeStore *store, uint32_t slotCap, uint32_t nextId, uint32_t countAfterSweep, uint32_t wraps, uint32_t dictCount);
void ch_shape_dict_restore_add(
    ChShapeStore *store,
    uint32_t id,
    uint32_t prevId,
    uint32_t slotCount,
    uint8_t special,
    const ChDictEntry *entries,
    uint32_t entryCount,
    const uint32_t *freeSlots,
    uint32_t freeSlotCount
);

#ifdef __cplusplus
}
#endif

#endif
