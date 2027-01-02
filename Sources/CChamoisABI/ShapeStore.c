/*
 * The shared and dictionary shapes of a VM and their properties. See include/ShapeStore.h.
 *
 * The properties of all shared shapes are in one block of 8-byte words: one table of entries for each chain of
 * shapes, in insertion order. A shape sees a prefix of one table, and the shapes on one chain of adds share the table:
 * an add to the shape that sees the whole table appends to it. Only an add to another shape of the chain, a delete, or
 * a change of attributes copies the entries. A table with more than CH_PROP_LINEAR_LIMIT entries has a hash index.
 *
 * A table that grows moves to a larger range of words, and its old range goes to a free list. So a pointer into the
 * block is valid only until the next change. The block holds no pointers, so a checkpoint copies it with memcpy.
 *
 * Dictionary shapes (ids in [CH_SHAPE_DICT_BASE, CH_SHAPE_DICT_END)) live in `store->dictSlots`, lazily allocated on
 * first use, so C property fast paths and GC marking can inspect them with zero Swift callbacks.
 */
// @ref LLP 0003#shared-property-store -- the layout of the block, and what a checkpoint copies
// @ref LLP 0003#dictionary-shapes -- one object per dictionary shape, a new id for each change

#include "include/ShapeStore.h"

#include <stdlib.h>
#include <string.h>

#define CH_PROP_LINEAR_LIMIT 12u
#define CH_PROP_MIN_LOG2     2u
#define CH_PROP_INDEX_LOG2   4u

/* The engine cannot continue without shapes, as in Swift code when an allocation fails. */
static void *ch_shape_check(void *p) {
    if (p == NULL) abort();
    return p;
}

/* ---- Ranges of words ---- */

static uint32_t ch_prop_take_range(ChShapeStore *store, uint32_t log2) {
    const uint32_t head = store->freeRanges[log2];
    if (head != 0u) {
        memcpy(&store->freeRanges[log2], store->words + (size_t)head * 8u, 4);
        return head;
    }
    const uint64_t size = (uint64_t)1u << log2;
    if (store->wordCount + size > store->wordCap) {
        while (store->wordCount + size > store->wordCap) store->wordCap *= 2u;
        /* The offsets have 32 bits: 32 GiB of entries. */
        if (store->wordCap > (uint64_t)UINT32_MAX + 1u) abort();
        store->words = (uint8_t *)ch_shape_check(realloc(store->words, (size_t)store->wordCap * 8u));
    }
    const uint32_t range = (uint32_t)store->wordCount;
    store->wordCount += size;
    return range;
}

static void ch_prop_release_range(ChShapeStore *store, uint32_t range, uint32_t log2) {
    memcpy(store->words + (size_t)range * 8u, &store->freeRanges[log2], 4);
    store->freeRanges[log2] = range;
}

/* ---- Tables of properties ---- */

static inline uint32_t *ch_prop_buckets(const ChShapeStore *store, const ChPropTable *t) {
    return (uint32_t *)(store->words + (size_t)t->buckets * 8u);
}

static void ch_prop_build_index(ChShapeStore *store, uint32_t table, uint32_t log2) {
    ChPropTable *t = &store->tables[table];
    const uint32_t n = t->count;
    while ((1ull << log2) < (uint64_t)n * 2u) log2++;
    if (t->buckets != 0u) ch_prop_release_range(store, t->buckets, (uint32_t)t->bucketsLog2 - 1u);
    t->buckets = ch_prop_take_range(store, log2 - 1u); /* two buckets in each word */
    t->bucketsLog2 = (uint8_t)log2;
    uint32_t *b = ch_prop_buckets(store, t);
    const ChPropEntry *e = ch_prop_entries(store, table);
    memset(b, 0, ((size_t)1u << log2) * 4u);
    const uint32_t mask = (1u << log2) - 1u;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t h = (e[i].atom * CH_PROP_HASH) & mask;
        while (b[h] != 0u) h = (h + 1u) & mask;
        b[h] = i + 1u;
    }
}

void ch_prop_table_index(ChShapeStore *store, uint32_t table) {
    if (store->tables[table].count > CH_PROP_LINEAR_LIMIT) ch_prop_build_index(store, table, CH_PROP_INDEX_LOG2);
}

uint32_t ch_prop_table_new(ChShapeStore *store, uint32_t capacity) {
    if (store->tableCount == store->tableCap) {
        store->tableCap *= 2u;
        store->tables = (ChPropTable *)ch_shape_check(realloc(store->tables, (size_t)store->tableCap * sizeof(ChPropTable)));
    }
    uint32_t log2 = CH_PROP_MIN_LOG2;
    while ((1ull << log2) < capacity) log2++;
    ChPropTable t = {0};
    t.entries = ch_prop_take_range(store, log2);
    t.entriesLog2 = (uint8_t)log2;
    store->tables[store->tableCount] = t;
    return store->tableCount++;
}

uint32_t ch_prop_table_copy(ChShapeStore *store, uint32_t source, uint32_t count, uint32_t extra) {
    const uint32_t table = ch_prop_table_new(store, count + extra);
    if (count > 0u) {
        memcpy(ch_prop_entries(store, table), ch_prop_entries(store, source), (size_t)count * sizeof(ChPropEntry));
        store->tables[table].count = count;
    }
    return table;
}

void ch_prop_table_append(ChShapeStore *store, uint32_t table, ChPropEntry entry) {
    ChPropTable *t = &store->tables[table];
    const uint32_t n = t->count;
    if (n == 1u << t->entriesLog2) {
        const uint32_t range = ch_prop_take_range(store, (uint32_t)t->entriesLog2 + 1u);
        memcpy(store->words + (size_t)range * 8u, ch_prop_entries(store, table), (size_t)n * sizeof(ChPropEntry));
        ch_prop_release_range(store, t->entries, t->entriesLog2);
        t->entries = range;
        t->entriesLog2++;
    }
    ch_prop_entries(store, table)[n] = entry;
    t->count = n + 1u;
    if (n + 1u <= CH_PROP_LINEAR_LIMIT) return;
    if (t->buckets == 0u) {
        ch_prop_build_index(store, table, CH_PROP_INDEX_LOG2);
    } else if (((uint64_t)n + 1u) * 10u >= (1ull << t->bucketsLog2) * 7u) {
        ch_prop_build_index(store, table, (uint32_t)t->bucketsLog2 + 1u);
    } else {
        uint32_t *b = ch_prop_buckets(store, t);
        const uint32_t mask = (1u << t->bucketsLog2) - 1u;
        uint32_t h = (entry.atom * CH_PROP_HASH) & mask;
        while (b[h] != 0u) h = (h + 1u) & mask;
        b[h] = n + 1u;
    }
}

static uint8_t ch_prop_table_all_default_attrs(const ChShapeStore *store, uint32_t table) {
    const uint32_t n = store->tables[table].count;
    const ChPropEntry *e = ch_prop_entries(store, table);
    for (uint32_t i = 0u; i < n; i++) {
        if (e[i].attrs != CH_PROP_DEFAULT_ATTRS) return 0u;
    }
    return 1u;
}

/* ---- Shared shapes ---- */

/* Gets the slabs for `count` shapes. A slab never moves. */
static void ch_shape_reserve(ChShapeStore *store, uint32_t count) {
    while ((uint64_t)store->slabCount << CH_SHAPE_SLAB_SHIFT < count) {
        if (store->slabCount == store->slabCap) {
            store->slabCap = store->slabCap == 0u ? 8u : store->slabCap * 2u;
            store->slabs = (ChShapeDesc **)ch_shape_check(realloc(store->slabs, (size_t)store->slabCap * sizeof(ChShapeDesc *)));
        }
        store->slabs[store->slabCount++] = (ChShapeDesc *)ch_shape_check(malloc(CH_SHAPE_SLAB_SIZE * sizeof(ChShapeDesc)));
    }
}

uint32_t ch_shape_append(ChShapeStore *store, ChShapeDesc shape) {
    const uint32_t shapeId = store->count;
    ch_shape_reserve(store, shapeId + 1u);
    *ch_shape_at(store, shapeId) = shape;
    store->count = shapeId + 1u;
    return shapeId;
}

/* Two times the size. The caller has added no entry since the check. */
static void ch_shape_grow_edges(ChShapeStore *store) {
    const uint32_t cap = store->extraEdgeCap == 0u ? 256u : store->extraEdgeCap * 2u, mask = cap - 1u;
    ChExtraEdgeEntry *edges = (ChExtraEdgeEntry *)ch_shape_check(malloc((size_t)cap * sizeof(ChExtraEdgeEntry)));
    for (uint32_t i = 0; i < cap; i++) edges[i] = (ChExtraEdgeEntry){CH_SHAPE_NONE, 0u, 0u, 0u, 0u, 0u};
    for (uint32_t i = 0; i < store->extraEdgeCap; i++) {
        const ChExtraEdgeEntry e = store->extraEdges[i];
        if (e.shape == CH_SHAPE_NONE) continue;
        uint32_t h = ch_shape_edge_hash(e.shape, e.atom, e.tag) & mask;
        while (edges[h].shape != CH_SHAPE_NONE) h = (h + 1u) & mask;
        edges[h] = e;
    }
    free(store->extraEdges);
    store->extraEdges = edges;
    store->extraEdgeCap = cap;
}

void ch_shape_record_edge(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint8_t tag, uint32_t target) {
    ChShapeDesc *s = ch_shape_at(store, shapeId);
    if (s->firstEdgeAtom == CH_SHAPE_NONE) {
        s->firstEdgeAtom = atom;
        s->firstEdgeTarget = target;
        s->firstEdgeMeta = tag;
        return;
    }
    s->firstEdgeMeta |= 0x80u;
    if (((uint64_t)store->extraEdgeCount + 1u) * 10u >= (uint64_t)store->extraEdgeCap * 7u) ch_shape_grow_edges(store);
    const uint32_t mask = store->extraEdgeCap - 1u;
    for (uint32_t h = ch_shape_edge_hash(shapeId, atom, tag) & mask;; h = (h + 1u) & mask) {
        ChExtraEdgeEntry *e = &store->extraEdges[h];
        if (e->shape == CH_SHAPE_NONE) {
            *e = (ChExtraEdgeEntry){shapeId, atom, target, tag, 0u, 0u};
            store->extraEdgeCount++;
            return;
        }
        if (e->shape == shapeId && e->atom == atom && e->tag == tag) {
            e->target = target;
            return;
        }
    }
}

uint32_t ch_shape_add_property(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t attrs, uint8_t tag, int unique) {
    const ChShapeDesc parent = *ch_shape_at(store, shapeId);
    const ChPropEntry entry = {atom, parent.propCount, (uint8_t)attrs, 0u};
    ChShapeDesc shape;
    shape.parent = shapeId;
    shape.atomId = atom;
    shape.slot = parent.propCount;
    shape.propCount = (uint16_t)(parent.propCount + 1u);
    shape.table = parent.table;
    if (store->tables[parent.table].count != parent.tableCount) {
        shape.table = ch_prop_table_copy(store, parent.table, parent.tableCount, 1u);
        /* The append below adds only the new entry to an index. */
        if (parent.tableCount > CH_PROP_LINEAR_LIMIT) ch_prop_build_index(store, shape.table, CH_PROP_INDEX_LOG2);
    }
    ch_prop_table_append(store, shape.table, entry);
    shape.tableCount = parent.tableCount + 1u;
    shape.firstEdgeAtom = CH_SHAPE_NONE;
    shape.firstEdgeTarget = 0u;
    shape.firstEdgeMeta = 0u;
    shape.defaultAttrsOnly = parent.defaultAttrsOnly != 0u && attrs == CH_PROP_DEFAULT_ATTRS;
    shape.special = (uint8_t)(parent.special | (atom == store->symPrimAtom ? CH_SHAPE_HAS_SYM_PRIM : 0u) |
                              (atom == store->lazyPropsAtom ? CH_SHAPE_HAS_LAZY_PROPS : 0u));
    shape.simple = CH_SHAPE_SIMPLE_UNKNOWN;
    const uint32_t target = ch_shape_append(store, shape);
    if (!unique) ch_shape_record_edge(store, shapeId, atom, tag, target);
    if (atom == store->watchedAtom && store->watchedAtomFlag != NULL) *store->watchedAtomFlag = 1u;
    return target;
}

uint32_t ch_shape_of_literal(ChShapeStore *store, const uint32_t *atoms, uint32_t count, uint32_t inlineCap) {
    if (count == 0u || count > CH_SHAPE_MAX_SLOTS) return CH_SHAPE_NONE;
    uint64_t hash = 14695981039346656037ull ^ (count > inlineCap ? inlineCap : UINT32_MAX);
    for (uint32_t i = 0; i < count; i++) hash = (hash ^ atoms[i]) * 1099511628211ull;
    uint32_t key = (uint32_t)(hash ^ (hash >> 32));
    if (key == CH_SHAPE_NONE) key = 0u;
    const uint8_t tag = ch_shape_edge_tag(CH_SHAPE_LITERAL, CH_PROP_DEFAULT_ATTRS, 0, count > inlineCap);
    const uint32_t known = ch_shape_edge(store, 0u, key, tag);
    if (known != CH_SHAPE_NONE) {
        const ChShapeDesc *s = ch_shape_at(store, known);
        const ChPropEntry *e = ch_prop_entries(store, s->table);
        uint32_t i = s->tableCount == count ? 0u : count + 1u;
        while (i < count && e[i].atom == atoms[i]) i++;
        if (i == count) return known;
    }
    const uint32_t table = ch_prop_table_new(store, count);
    ChPropEntry *entries = ch_prop_entries(store, table);
    uint8_t special = 0u;
    for (uint32_t i = 0; i < count; i++) {
        entries[i] = (ChPropEntry){atoms[i], (uint16_t)i, CH_PROP_DEFAULT_ATTRS, 0u};
        if (atoms[i] == store->symPrimAtom) special |= CH_SHAPE_HAS_SYM_PRIM;
        if (atoms[i] == store->lazyPropsAtom) special |= CH_SHAPE_HAS_LAZY_PROPS;
        if (atoms[i] == store->watchedAtom && store->watchedAtomFlag != NULL) *store->watchedAtomFlag = 1u;
    }
    store->tables[table].count = count;
    ch_prop_table_index(store, table);
    for (uint32_t i = 0; i < count; i++) {
        if (ch_prop_find(store, table, count, atoms[i]) == (int32_t)i) continue;
        /* Only a damaged file has a name two times. */
        const ChPropTable t = store->tables[table];
        if (t.buckets != 0u) ch_prop_release_range(store, t.buckets, (uint32_t)t.bucketsLog2 - 1u);
        ch_prop_release_range(store, t.entries, t.entriesLog2);
        store->tableCount--;
        return CH_SHAPE_NONE;
    }
    const ChShapeDesc shape = {
        .parent = 0u, .atomId = 0u, .slot = 0u, .propCount = (uint16_t)count, .table = table, .tableCount = count,
        .firstEdgeAtom = CH_SHAPE_NONE, .firstEdgeTarget = 0u, .firstEdgeMeta = 0u, .defaultAttrsOnly = 1u,
        .special = special, .simple = CH_SHAPE_SIMPLE_UNKNOWN,
    };
    const uint32_t target = ch_shape_append(store, shape);
    if (known == CH_SHAPE_NONE) ch_shape_record_edge(store, 0u, key, tag, target);
    return target;
}

void ch_shape_store_clear_batch_cache(ChShapeStore *store) {
    if (store->batchCache == NULL) return;
    for (uint32_t i = 0u; i < CH_BATCH_SHAPE_CACHE_SIZE; i++) {
        store->batchCache[i].hash = 0u;
        store->batchCache[i].startShape = CH_SHAPE_NONE;
        store->batchCache[i].targetShape = 0u;
        store->batchCache[i].inlineKey = 0u;
        store->batchCache[i].addedCount = 0u;
        store->batchCache[i].pad = 0u;
        store->batchCache[i].accMask = 0u;
    }
}

uint32_t ch_shape_add_batch(
    ChShapeStore *store,
    uint32_t startShape,
    uint16_t inlineCap,
    const ChBatchShapeEntry *entries,
    uint32_t addCount,
    uint32_t *outFirstSlot
) {
    if (addCount == 0u) {
        if (CH_SHAPE_IS_DICT(startShape)) {
            const ChDictShape *d = ch_shape_dict(store, startShape);
            if (d == NULL) return CH_SHAPE_NONE;
            if (outFirstSlot != NULL) *outFirstSlot = d->slotCount;
            return startShape;
        }
        if (startShape >= store->count) return CH_SHAPE_NONE;
        if (outFirstSlot != NULL) *outFirstSlot = ch_shape_at(store, startShape)->propCount;
        return startShape;
    }
    if (CH_SHAPE_IS_DICT(startShape) || startShape >= store->count) return CH_SHAPE_NONE;
    const ChShapeDesc parent = *ch_shape_at(store, startShape);
    if (parent.propCount != parent.tableCount) return CH_SHAPE_NONE;
    const uint32_t existingCount = parent.propCount;
    const uint32_t totalCount = existingCount + addCount;
    if (totalCount > CH_SHAPE_MAX_SLOTS) return CH_SHAPE_NONE;

    if (existingCount > 0u) {
        for (uint32_t k = 0u; k < addCount; k++) {
            if (ch_prop_find(store, parent.table, existingCount, entries[k].atom) >= 0) return CH_SHAPE_NONE;
        }
    }

    const uint16_t effectiveInlineKey = (totalCount <= (uint32_t)inlineCap) ? 0xFFFFu : inlineCap;
    uint64_t h = 14695981039346656037ull;
    h ^= (uint64_t)startShape;
    h *= 1099511628211ull;
    h ^= (uint64_t)effectiveInlineKey | ((uint64_t)addCount << 16);
    h *= 1099511628211ull;

    uint64_t accMask = 0u;
    int hasHighAccessor = 0;
    uint8_t allDefaultAttrs = 1u;
    uint8_t batchSpecial = 0u;
    const uint32_t watch = store->watchedAtom;
    const uint32_t symAtom = store->symPrimAtom;
    const uint32_t lazyAtom = store->lazyPropsAtom;
    const int parentHasLazy = (parent.special & CH_SHAPE_HAS_LAZY_PROPS) != 0u;

    for (uint32_t k = 0u; k < addCount; k++) {
        const uint32_t a = entries[k].atom;
        const uint8_t at = entries[k].attrs;
        const uint8_t isAcc = entries[k].isAccessor;
        if (at != CH_PROP_DEFAULT_ATTRS) allDefaultAttrs = 0u;
        if (isAcc != 0u) {
            if (k < 64u) accMask |= (1ull << k);
            else hasHighAccessor = 1;
        }
        if (a == watch && store->watchedAtomFlag != NULL) *store->watchedAtomFlag = 1u;
        if (a == symAtom) batchSpecial |= CH_SHAPE_HAS_SYM_PRIM;
        if (a == lazyAtom) batchSpecial |= CH_SHAPE_HAS_LAZY_PROPS;
        const uint64_t packed = (uint64_t)a | ((uint64_t)at << 32) | (isAcc != 0u ? (1ull << 40) : 0ull);
        h ^= packed;
        h *= 1099511628211ull;
    }

    const int cacheable = !parentHasLazy && (batchSpecial & CH_SHAPE_HAS_LAZY_PROPS) == 0u &&
                          !hasHighAccessor && addCount <= 0xFFFFu;
    const uint32_t slotIdx = (uint32_t)(h ^ (h >> 32)) & CH_BATCH_SHAPE_CACHE_MASK;
    if (cacheable && store->batchCache != NULL) {
        const ChBatchShapeSlot *c = &store->batchCache[slotIdx];
        if (c->hash == h &&
            c->startShape == startShape &&
            c->inlineKey == effectiveInlineKey &&
            c->addedCount == addCount &&
            c->accMask == accMask &&
            c->targetShape < store->count) {
            const ChShapeDesc *target = ch_shape_at(store, c->targetShape);
            if (target->tableCount == totalCount) {
                const ChPropEntry *te = ch_prop_entries(store, target->table) + existingCount;
                uint32_t k = 0u;
                while (k < addCount && te[k].atom == entries[k].atom && te[k].attrs == entries[k].attrs) k++;
                if (k == addCount) {
                    if (outFirstSlot != NULL) *outFirstSlot = existingCount;
                    return c->targetShape;
                }
            }
        }
    }

    const uint32_t tableId = ch_prop_table_copy(store, parent.table, existingCount, addCount);
    ChPropEntry *dst = ch_prop_entries(store, tableId) + existingCount;
    for (uint32_t k = 0u; k < addCount; k++) {
        dst[k] = (ChPropEntry){entries[k].atom, (uint16_t)(existingCount + k), entries[k].attrs, 0u};
    }
    store->tables[tableId].count = totalCount;
    ch_prop_table_index(store, tableId);

    const ChShapeDesc shape = {
        .parent = startShape,
        .atomId = entries[addCount - 1u].atom,
        .slot = (uint16_t)(totalCount - 1u),
        .propCount = (uint16_t)totalCount,
        .table = tableId,
        .tableCount = totalCount,
        .firstEdgeAtom = CH_SHAPE_NONE,
        .firstEdgeTarget = 0u,
        .firstEdgeMeta = 0u,
        .defaultAttrsOnly = (uint8_t)(parent.defaultAttrsOnly != 0u && allDefaultAttrs != 0u),
        .special = (uint8_t)(parent.special | batchSpecial),
        .simple = CH_SHAPE_SIMPLE_UNKNOWN,
    };
    const uint32_t newId = ch_shape_append(store, shape);

    if (cacheable) {
        if (store->batchCache == NULL) {
            store->batchCache = (ChBatchShapeSlot *)ch_shape_check(
                malloc(CH_BATCH_SHAPE_CACHE_SIZE * sizeof(ChBatchShapeSlot))
            );
            ch_shape_store_clear_batch_cache(store);
        }
        store->batchCache[slotIdx] = (ChBatchShapeSlot){
            .hash = h,
            .startShape = startShape,
            .targetShape = newId,
            .inlineKey = effectiveInlineKey,
            .addedCount = (uint16_t)addCount,
            .pad = 0u,
            .accMask = accMask,
        };
    }
    if (outFirstSlot != NULL) *outFirstSlot = existingCount;
    return newId;
}

/* ---- Dictionary shapes ---- */

static void ch_dict_free(ChDictShape *d) {
    if (d == NULL) return;
    free(d->entries);
    free(d->buckets);
    free(d->freeSlots);
    free(d);
}

static ChDictShape *ch_dict_new(uint32_t entryCap, uint32_t bucketCap) {
    ChDictShape *d = (ChDictShape *)ch_shape_check(calloc(1u, sizeof(ChDictShape)));
    if (entryCap > 0u) {
        d->entries = (ChDictEntry *)ch_shape_check(malloc((size_t)entryCap * sizeof(ChDictEntry)));
        d->entryCap = entryCap;
    }
    uint32_t bCap = 16u;
    while (bCap < bucketCap) bCap <<= 1u;
    d->buckets = (uint32_t *)ch_shape_check(calloc(bCap, sizeof(uint32_t)));
    d->bucketCap = bCap;
    return d;
}

static void ch_dict_rebuild_index(ChDictShape *d, uint32_t minBuckets) {
    uint32_t cap = 16u;
    while (cap < minBuckets) cap <<= 1u;
    if (cap != d->bucketCap) {
        free(d->buckets);
        d->buckets = (uint32_t *)ch_shape_check(malloc((size_t)cap * sizeof(uint32_t)));
        d->bucketCap = cap;
    }
    memset(d->buckets, 0, (size_t)cap * sizeof(uint32_t));
    const uint32_t mask = cap - 1u;
    const ChDictEntry *e = d->entries;
    uint32_t *b = d->buckets;
    for (uint32_t i = 0u; i < d->entryCount; i++) {
        if (e[i].atom == CH_DICT_DEAD_ATOM) continue;
        uint32_t h = (e[i].atom * CH_PROP_HASH) & mask;
        while (b[h] != 0u) h = (h + 1u) & mask;
        b[h] = i + 1u;
    }
}

static void ch_dict_compact_entries(ChDictShape *d) {
    uint32_t w = 0u;
    ChDictEntry *e = d->entries;
    for (uint32_t r = 0u; r < d->entryCount; r++) {
        if (e[r].atom != CH_DICT_DEAD_ATOM) {
            if (w != r) e[w] = e[r];
            w++;
        }
    }
    d->entryCount = w;
}

static void ch_dict_push_free_slot(ChDictShape *d, uint32_t slot) {
    if (d->freeSlotCount == d->freeSlotCap) {
        const uint32_t newCap = d->freeSlotCap == 0u ? 16u : d->freeSlotCap * 2u;
        d->freeSlots = (uint32_t *)ch_shape_check(realloc(d->freeSlots, (size_t)newCap * sizeof(uint32_t)));
        d->freeSlotCap = newCap;
    }
    d->freeSlots[d->freeSlotCount++] = slot;
}

static void ch_dict_append_entry(ChDictShape *d, ChDictEntry entry) {
    if (d->entryCount == d->entryCap) {
        const uint32_t newCap = d->entryCap == 0u ? 16u : d->entryCap * 2u;
        d->entries = (ChDictEntry *)ch_shape_check(realloc(d->entries, (size_t)newCap * sizeof(ChDictEntry)));
        d->entryCap = newCap;
    }
    d->entries[d->entryCount++] = entry;
    d->liveCount++;
    if (entry.attrs != CH_PROP_DEFAULT_ATTRS) d->nonDefaultAttrCount++;
    if ((uint64_t)d->entryCount * 10u >= (uint64_t)d->bucketCap * 7u) {
        const uint32_t dead = d->entryCount - d->liveCount;
        if (dead * 2u > d->entryCount) ch_dict_compact_entries(d);
        const uint32_t minB = d->entryCount * 2u > 16u ? d->entryCount * 2u : 16u;
        ch_dict_rebuild_index(d, minB);
    } else {
        const uint32_t mask = d->bucketCap - 1u;
        uint32_t h = (entry.atom * CH_PROP_HASH) & mask;
        while (d->buckets[h] != 0u) h = (h + 1u) & mask;
        d->buckets[h] = d->entryCount;
    }
}

static int32_t ch_dict_find_idx(const ChDictShape *d, uint32_t atom) {
    const uint32_t mask = d->bucketCap - 1u;
    const uint32_t *b = d->buckets;
    const ChDictEntry *e = d->entries;
    for (uint32_t h = (atom * CH_PROP_HASH) & mask;; h = (h + 1u) & mask) {
        const uint32_t v = b[h];
        if (v == 0u) return -1;
        if (e[v - 1u].atom == atom) return (int32_t)(v - 1u);
    }
}

static uint32_t ch_dict_insert(ChShapeStore *store, ChDictShape *d, uint32_t atom, uint8_t attrs) {
    uint32_t slot;
    if (d->freeSlotCount > 0u) {
        slot = d->freeSlots[--d->freeSlotCount];
    } else {
        slot = d->slotCount++;
    }
    ch_dict_append_entry(d, (ChDictEntry){atom, slot, attrs, 0u, 0u});
    if (atom == store->symPrimAtom) d->special |= CH_SHAPE_HAS_SYM_PRIM;
    if (atom == store->lazyPropsAtom) d->special |= CH_SHAPE_HAS_LAZY_PROPS;
    if (atom == store->watchedAtom && store->watchedAtomFlag != NULL) *store->watchedAtomFlag = 1u;
    return slot;
}

static void ch_dict_remove_at(ChDictShape *d, uint32_t idx) {
    const ChDictEntry e = d->entries[idx];
    if (e.attrs != CH_PROP_DEFAULT_ATTRS) d->nonDefaultAttrCount--;
    d->entries[idx].atom = CH_DICT_DEAD_ATOM;
    d->liveCount--;
    ch_dict_push_free_slot(d, e.slot);
    const uint32_t dead = d->entryCount - d->liveCount;
    if (dead > 32u && dead > d->liveCount) {
        ch_dict_compact_entries(d);
        const uint32_t minB = d->entryCount * 2u > 16u ? d->entryCount * 2u : 16u;
        ch_dict_rebuild_index(d, minB);
    }
}

static ChDictShape *ch_dict_copy(const ChDictShape *src) {
    ChDictShape *c = (ChDictShape *)ch_shape_check(calloc(1u, sizeof(ChDictShape)));
    if (src->entryCount > 0u) {
        c->entries = (ChDictEntry *)ch_shape_check(malloc((size_t)src->entryCount * sizeof(ChDictEntry)));
        memcpy(c->entries, src->entries, (size_t)src->entryCount * sizeof(ChDictEntry));
        c->entryCount = src->entryCount;
        c->entryCap = src->entryCount;
    }
    c->bucketCap = src->bucketCap;
    c->buckets = (uint32_t *)ch_shape_check(malloc((size_t)src->bucketCap * sizeof(uint32_t)));
    memcpy(c->buckets, src->buckets, (size_t)src->bucketCap * sizeof(uint32_t));
    c->liveCount = src->liveCount;
    c->slotCount = src->slotCount;
    if (src->freeSlotCount > 0u) {
        c->freeSlots = (uint32_t *)ch_shape_check(malloc((size_t)src->freeSlotCount * sizeof(uint32_t)));
        memcpy(c->freeSlots, src->freeSlots, (size_t)src->freeSlotCount * sizeof(uint32_t));
        c->freeSlotCount = src->freeSlotCount;
        c->freeSlotCap = src->freeSlotCount;
    }
    c->nonDefaultAttrCount = src->nonDefaultAttrCount;
    c->special = src->special;
    return c;
}

static ChDictShape *ch_dict_copy_of_shared(const ChShapeStore *store, uint32_t sharedShapeId) {
    const ChShapeDesc *s = ch_shape_at(store, sharedShapeId);
    const uint32_t count = s->tableCount;
    const uint32_t propCount = s->propCount;
    ChDictShape *d = ch_dict_new(count + 8u, count * 2u > 16u ? count * 2u : 16u);
    d->slotCount = propCount;
    d->special = s->special;
    uint8_t *used = NULL;
    if (count < propCount) {
        used = (uint8_t *)ch_shape_check(calloc(propCount, 1u));
    }
    const ChPropEntry *pe = ch_prop_entries(store, s->table);
    for (uint32_t i = 0u; i < count; i++) {
        ch_dict_append_entry(d, (ChDictEntry){pe[i].atom, (uint32_t)pe[i].slot, pe[i].attrs, 0u, 0u});
        if (used != NULL && pe[i].slot < propCount) used[pe[i].slot] = 1u;
    }
    if (used != NULL) {
        for (int64_t slot = (int64_t)propCount - 1; slot >= 0; slot--) {
            if (!used[slot]) ch_dict_push_free_slot(d, (uint32_t)slot);
        }
        free(used);
    }
    return d;
}

static void ch_dict_ensure_slots(ChShapeStore *store, uint32_t minCap) {
    if (store->dictSlots != NULL) return;
    uint32_t cap = 64u;
    while (cap < minCap) cap <<= 1u;
    store->dictSlots = (ChDictShape **)ch_shape_check(calloc(cap, sizeof(ChDictShape *)));
    store->dictSlotCap = cap;
}

static void ch_dict_grow_slots(ChShapeStore *store) {
    const uint32_t oldCap = store->dictSlotCap;
    const uint32_t oldMask = oldCap - 1u;
    if (oldCap >= store->dictIdLimit - CH_SHAPE_DICT_BASE) abort();
    const uint32_t newCap = oldCap * 2u;
    const uint32_t newMask = newCap - 1u;
    ChDictShape **newSlots = (ChDictShape **)ch_shape_check(calloc(newCap, sizeof(ChDictShape *)));
    ChDictShape **oldSlots = store->dictSlots;
    for (uint32_t i = 0u; i < oldCap; i++) {
        ChDictShape *d = oldSlots[i];
        if (d == NULL) continue;
        if (d->id != 0u && (d->id & oldMask) == i) newSlots[d->id & newMask] = d;
        if (d->prevId != 0u && (d->prevId & oldMask) == i) newSlots[d->prevId & newMask] = d;
    }
    free(oldSlots);
    store->dictSlots = newSlots;
    store->dictSlotCap = newCap;
}

static void ch_dict_assign_id(ChShapeStore *store, ChDictShape *d) {
    if (store->dictSlots == NULL) ch_dict_ensure_slots(store, 64u);
    if ((store->dictIdsInUse + 1u) * 2u > store->dictSlotCap) ch_dict_grow_slots(store);
    const uint32_t mask = store->dictSlotCap - 1u;
    for (;;) {
        if (store->nextDictId >= store->dictIdLimit) {
            store->nextDictId = CH_SHAPE_DICT_BASE;
            store->dictIdWraps++;
            if (store->onDictIdWrap != NULL) store->onDictIdWrap(store->dictCallbackCtx);
        }
        const uint32_t id = store->nextDictId++;
        if (store->dictSlots[id & mask] == NULL) {
            store->dictSlots[id & mask] = d;
            store->dictIdsInUse++;
            d->id = id;
            return;
        }
    }
}

static void ch_dict_release_id(ChShapeStore *store, uint32_t id) {
    if (id == 0u || store->dictSlots == NULL) return;
    store->dictSlots[id & (store->dictSlotCap - 1u)] = NULL;
    store->dictIdsInUse--;
}

static uint32_t ch_dict_renew_id(ChShapeStore *store, ChDictShape *d, uint32_t fromShapeId) {
    ch_dict_release_id(store, fromShapeId == d->id ? d->prevId : d->id);
    d->prevId = fromShapeId;
    d->id = 0u;
    ch_dict_assign_id(store, d);
    if (store->dictSweepActive != 0u) d->marked = 1u;
    store->lastTouchedDict = d;
    return d->id;
}

static uint32_t ch_dict_register(ChShapeStore *store, ChDictShape *d) {
    d->prevId = 0u;
    ch_dict_assign_id(store, d);
    if (store->dictSweepActive != 0u) d->marked = 1u;
    store->lastTouchedDict = d;
    store->dictCount++;
    const uint32_t doubled = store->dictCountAfterSweep * 2u;
    const uint32_t threshold = store->dictSweepMinimum > doubled ? store->dictSweepMinimum : doubled;
    if (store->dictSweepWanted == 0u && store->dictCount > threshold) {
        store->dictSweepWanted = 1u;
        if (store->onDictSweepWanted != NULL) store->onDictSweepWanted(store->dictCallbackCtx);
    }
    return d->id;
}

uint32_t ch_shape_make_dict(ChShapeStore *store, uint32_t shapeId) {
    ChDictShape *d;
    if (CH_SHAPE_IS_DICT(shapeId)) {
        const ChDictShape *src = ch_shape_dict(store, shapeId);
        if (src == NULL) abort();
        d = ch_dict_copy(src);
    } else {
        d = ch_dict_copy_of_shared(store, shapeId);
    }
    return ch_dict_register(store, d);
}

uint32_t ch_shape_dict_add(ChShapeStore *store, uint32_t shapeId, uint32_t atom, uint32_t attrs, uint32_t *outSlot) {
    ChDictShape *d = ch_shape_dict(store, shapeId);
    if (d == NULL) abort();
    const int32_t existing = ch_dict_find_idx(d, atom);
    if (existing >= 0) {
        if (outSlot != NULL) *outSlot = d->entries[existing].slot;
        return shapeId;
    }
    const uint32_t slot = ch_dict_insert(store, d, atom, (uint8_t)attrs);
    if (outSlot != NULL) *outSlot = slot;
    return ch_dict_renew_id(store, d, shapeId);
}

uint32_t ch_shape_dict_add_from_shared(ChShapeStore *store, uint32_t sharedShapeId, uint32_t atom, uint32_t attrs, uint32_t *outSlot) {
    ChDictShape *d = ch_dict_copy_of_shared(store, sharedShapeId);
    const uint32_t slot = ch_dict_insert(store, d, atom, (uint8_t)attrs);
    if (outSlot != NULL) *outSlot = slot;
    return ch_dict_register(store, d);
}

uint32_t ch_shape_set_attrs(
    ChShapeStore *store,
    uint32_t shapeId,
    uint32_t atom,
    uint32_t attrs,
    int accessor,
    int kindChanged
) {
    if (CH_SHAPE_IS_DICT(shapeId)) {
        ChDictShape *d = ch_shape_dict(store, shapeId);
        if (d == NULL) abort();
        const int32_t idx = ch_dict_find_idx(d, atom);
        if (idx < 0) return shapeId;
        const uint8_t old = d->entries[idx].attrs;
        const uint8_t next = (uint8_t)attrs;
        if (old == next && !kindChanged) return shapeId;
        if (old != next) {
            if (old != CH_PROP_DEFAULT_ATTRS) d->nonDefaultAttrCount--;
            if (next != CH_PROP_DEFAULT_ATTRS) d->nonDefaultAttrCount++;
            d->entries[idx].attrs = next;
        }
        return ch_dict_renew_id(store, d, shapeId);
    }
    const ChShapeDesc s = *ch_shape_at(store, shapeId);
    const int32_t i = ch_prop_find(store, s.table, s.tableCount, atom);
    if (i < 0) return shapeId;
    const uint8_t oldAttrs = ch_prop_entries(store, s.table)[i].attrs;
    if (!kindChanged && oldAttrs == (uint8_t)attrs) return shapeId;
    const uint8_t tag = ch_shape_edge_tag(CH_SHAPE_SET_ATTRS, attrs, accessor, 0);
    const uint32_t known = ch_shape_edge(store, shapeId, atom, tag);
    if (known != CH_SHAPE_NONE) return known;
    const uint32_t table = ch_prop_table_copy(store, s.table, s.tableCount, 0u);
    ch_prop_entries(store, table)[i].attrs = (uint8_t)attrs;
    ch_prop_table_index(store, table);
    const ChShapeDesc shape = {
        .parent = shapeId, .atomId = 0u, .slot = 0u, .propCount = s.propCount, .table = table, .tableCount = s.tableCount,
        .firstEdgeAtom = CH_SHAPE_NONE, .firstEdgeTarget = 0u, .firstEdgeMeta = 0u,
        .defaultAttrsOnly = ch_prop_table_all_default_attrs(store, table),
        .special = s.special, .simple = CH_SHAPE_SIMPLE_UNKNOWN,
    };
    const uint32_t newId = ch_shape_append(store, shape);
    ch_shape_record_edge(store, shapeId, atom, tag, newId);
    return newId;
}

uint32_t ch_shape_delete_property(ChShapeStore *store, uint32_t shapeId, uint32_t atom) {
    if (CH_SHAPE_IS_DICT(shapeId)) {
        ChDictShape *d = ch_shape_dict(store, shapeId);
        if (d == NULL) abort();
        const int32_t idx = ch_dict_find_idx(d, atom);
        if (idx < 0) return shapeId;
        ch_dict_remove_at(d, (uint32_t)idx);
        if (atom == store->symPrimAtom) d->special &= (uint8_t)~CH_SHAPE_HAS_SYM_PRIM;
        if (atom == store->lazyPropsAtom) d->special &= (uint8_t)~CH_SHAPE_HAS_LAZY_PROPS;
        return ch_dict_renew_id(store, d, shapeId);
    }
    const uint8_t tag = ch_shape_edge_tag(CH_SHAPE_DELETE, 0u, 0, 0);
    const uint32_t known = ch_shape_edge(store, shapeId, atom, tag);
    if (known != CH_SHAPE_NONE) return known;
    const ChShapeDesc s = *ch_shape_at(store, shapeId);
    const int32_t i = ch_prop_find(store, s.table, s.tableCount, atom);
    if (i < 0) return shapeId;
    const uint32_t table = ch_prop_table_copy(store, s.table, s.tableCount, 0u);
    ChPropEntry *e = ch_prop_entries(store, table);
    const uint32_t n = store->tables[table].count;
    if ((uint32_t)i + 1u < n) {
        memmove(e + i, e + i + 1, (size_t)(n - (uint32_t)i - 1u) * sizeof(ChPropEntry));
    }
    store->tables[table].count = n - 1u;
    ch_prop_table_index(store, table);
    uint8_t special = s.special;
    if (atom == store->symPrimAtom) special &= (uint8_t)~CH_SHAPE_HAS_SYM_PRIM;
    if (atom == store->lazyPropsAtom) special &= (uint8_t)~CH_SHAPE_HAS_LAZY_PROPS;
    const ChShapeDesc shape = {
        .parent = shapeId, .atomId = 0u, .slot = 0u, .propCount = s.propCount, .table = table, .tableCount = s.tableCount - 1u,
        .firstEdgeAtom = CH_SHAPE_NONE, .firstEdgeTarget = 0u, .firstEdgeMeta = 0u,
        .defaultAttrsOnly = ch_prop_table_all_default_attrs(store, table),
        .special = special, .simple = CH_SHAPE_SIMPLE_UNKNOWN,
    };
    const uint32_t newId = ch_shape_append(store, shape);
    ch_shape_record_edge(store, shapeId, atom, tag, newId);
    return newId;
}

void ch_shape_dict_begin_sweep(ChShapeStore *store) {
    store->dictSweepActive = 1u;
    if (store->dictSlots == NULL) return;
    const uint32_t cap = store->dictSlotCap, mask = cap - 1u;
    for (uint32_t i = 0u; i < cap; i++) {
        ChDictShape *d = store->dictSlots[i];
        if (d != NULL && (d->id & mask) == i) d->marked = 0u;
    }
}

void ch_shape_dict_cancel_sweep(ChShapeStore *store) {
    store->dictSweepActive = 0u;
}

uint32_t ch_shape_dict_sweep_unmarked(ChShapeStore *store) {
    uint32_t freed = 0u;
    if (store->dictSlots != NULL) {
        const uint32_t cap = store->dictSlotCap, mask = cap - 1u;
        for (uint32_t i = 0u; i < cap; i++) {
            ChDictShape *d = store->dictSlots[i];
            if (d == NULL || (d->id & mask) != i) continue;
            if (d->marked != 0u || d->pinned != 0u || d == store->lastTouchedDict) continue;
            const uint32_t id = d->id;
            const uint32_t prevId = d->prevId;
            ch_dict_release_id(store, id);
            ch_dict_release_id(store, prevId);
            ch_dict_free(d);
            freed++;
        }
    }
    store->dictSweepActive = 0u;
    store->dictCount -= freed;
    store->dictCountAfterSweep = store->dictCount;
    store->dictSweepWanted = 0u;
    return freed;
}

void ch_shape_dict_pin(ChShapeStore *store, uint32_t shapeId) {
    ChDictShape *d = ch_shape_dict(store, shapeId);
    if (d == NULL || d->pinned != 0u) return;
    d->pinned = 1u;
    if (store->pinnedDictCount == store->pinnedDictCap) {
        const uint32_t newCap = store->pinnedDictCap == 0u ? 16u : store->pinnedDictCap * 2u;
        store->pinnedDicts = (ChDictShape **)ch_shape_check(realloc(store->pinnedDicts, (size_t)newCap * sizeof(ChDictShape *)));
        store->pinnedDictCap = newCap;
    }
    store->pinnedDicts[store->pinnedDictCount++] = d;
}

void ch_shape_dict_unpin(ChShapeStore *store, uint32_t toCount) {
    while (store->pinnedDictCount > toCount) {
        store->pinnedDicts[--store->pinnedDictCount]->pinned = 0u;
    }
}

void ch_shape_dict_foreach(const ChShapeStore *store, void (*fn)(void *ctx, const ChDictShape *d), void *ctx) {
    if (store->dictSlots == NULL) return;
    const uint32_t cap = store->dictSlotCap, mask = cap - 1u;
    for (uint32_t i = 0u; i < cap; i++) {
        const ChDictShape *d = store->dictSlots[i];
        if (d != NULL && (d->id & mask) == i) fn(ctx, d);
    }
}

static void ch_dict_free_all(ChShapeStore *store) {
    if (store->dictSlots != NULL) {
        const uint32_t cap = store->dictSlotCap, mask = cap - 1u;
        for (uint32_t i = 0u; i < cap; i++) {
            ChDictShape *d = store->dictSlots[i];
            if (d == NULL || (d->id & mask) != i) continue;
            if (d->prevId != 0u) store->dictSlots[d->prevId & mask] = NULL;
            store->dictSlots[i] = NULL;
            ch_dict_free(d);
        }
        free(store->dictSlots);
        store->dictSlots = NULL;
    }
    store->dictSlotCap = 0u;
    store->dictIdsInUse = 0u;
    store->dictCount = 0u;
    store->lastTouchedDict = NULL;
    store->pinnedDictCount = 0u;
    store->dictSweepActive = 0u;
    store->dictSweepWanted = 0u;
}

void ch_shape_dict_restore_begin(
    ChShapeStore *store,
    uint32_t slotCap,
    uint32_t nextId,
    uint32_t countAfterSweep,
    uint32_t wraps,
    uint32_t dictCount
) {
    ch_dict_free_all(store);
    const uint32_t cap = slotCap < 64u ? 64u : slotCap;
    if (dictCount > 0u || cap > 64u) {
        store->dictSlots = (ChDictShape **)ch_shape_check(calloc(cap, sizeof(ChDictShape *)));
        store->dictSlotCap = cap;
    }
    store->nextDictId = nextId;
    store->dictCountAfterSweep = countAfterSweep;
    store->dictIdWraps = wraps;
}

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
) {
    if (store->dictSlots == NULL) ch_dict_ensure_slots(store, 64u);
    const uint32_t minB = entryCount * 2u > 16u ? entryCount * 2u : 16u;
    ChDictShape *d = ch_dict_new(entryCount, minB);
    d->id = id;
    d->prevId = prevId;
    d->slotCount = slotCount;
    d->special = special;
    if (entryCount > 0u) {
        memcpy(d->entries, entries, (size_t)entryCount * sizeof(ChDictEntry));
        d->entryCount = entryCount;
        for (uint32_t i = 0u; i < entryCount; i++) {
            if (entries[i].atom != CH_DICT_DEAD_ATOM) {
                d->liveCount++;
                if (entries[i].attrs != CH_PROP_DEFAULT_ATTRS) d->nonDefaultAttrCount++;
            }
        }
        ch_dict_rebuild_index(d, minB);
    }
    if (freeSlotCount > 0u) {
        d->freeSlots = (uint32_t *)ch_shape_check(malloc((size_t)freeSlotCount * sizeof(uint32_t)));
        memcpy(d->freeSlots, freeSlots, (size_t)freeSlotCount * sizeof(uint32_t));
        d->freeSlotCount = freeSlotCount;
        d->freeSlotCap = freeSlotCount;
    }
    const uint32_t mask = store->dictSlotCap - 1u;
    store->dictSlots[id & mask] = d;
    store->dictIdsInUse++;
    if (prevId != 0u) {
        store->dictSlots[prevId & mask] = d;
        store->dictIdsInUse++;
    }
    store->dictCount++;
}

/* ---- The store ---- */

ChShapeStore *ch_shape_store_new(void) {
    ChShapeStore *store = (ChShapeStore *)ch_shape_check(calloc(1u, sizeof(ChShapeStore)));
    store->watchedAtom = store->symPrimAtom = store->lazyPropsAtom = CH_SHAPE_NONE;
    store->wordCap = 8192u;
    store->words = (uint8_t *)ch_shape_check(malloc((size_t)store->wordCap * 8u));
    store->wordCount = 1u; /* offset 0 means "none" */
    store->tableCap = 1024u;
    store->tables = (ChPropTable *)ch_shape_check(malloc((size_t)store->tableCap * sizeof(ChPropTable)));
    store->nextDictId = CH_SHAPE_DICT_BASE;
    store->dictIdLimit = CH_SHAPE_DICT_END;
    store->dictSweepMinimum = 4096u;
    return store;
}

void ch_shape_store_free(ChShapeStore *store) {
    ch_dict_free_all(store);
    free(store->pinnedDicts);
    free(store->batchCache);
    for (uint32_t i = 0; i < store->slabCount; i++) free(store->slabs[i]);
    free(store->slabs);
    free(store->words);
    free(store->tables);
    free(store->extraEdges);
    free(store);
}

void ch_shape_store_set_count(ChShapeStore *store, uint32_t count) {
    ch_shape_reserve(store, count);
    store->count = count;
}

void ch_shape_store_set_properties(ChShapeStore *store, const uint8_t *words, uint64_t wordCount,
                                   const ChPropTable *tables, uint32_t tableCount, const uint32_t *freeRanges) {
    if (wordCount > store->wordCap) {
        while (wordCount > store->wordCap) store->wordCap *= 2u;
        free(store->words);
        store->words = (uint8_t *)ch_shape_check(malloc((size_t)store->wordCap * 8u));
    }
    memcpy(store->words + 8, words + 8, (size_t)(wordCount - 1u) * 8u);
    store->wordCount = wordCount;
    if (tableCount > store->tableCap) {
        while (tableCount > store->tableCap) store->tableCap *= 2u;
        free(store->tables);
        store->tables = (ChPropTable *)ch_shape_check(malloc((size_t)store->tableCap * sizeof(ChPropTable)));
    }
    if (tableCount > 0u) memcpy(store->tables, tables, (size_t)tableCount * sizeof(ChPropTable));
    store->tableCount = tableCount;
    memcpy(store->freeRanges, freeRanges, sizeof(store->freeRanges));
}

void ch_shape_store_set_edges(ChShapeStore *store, const ChExtraEdgeEntry *edges, uint32_t cap, uint32_t count) {
    if (cap != store->extraEdgeCap) {
        free(store->extraEdges);
        store->extraEdges = cap == 0u ? NULL : (ChExtraEdgeEntry *)ch_shape_check(malloc((size_t)cap * sizeof(ChExtraEdgeEntry)));
        store->extraEdgeCap = cap;
    }
    if (cap > 0u) memcpy(store->extraEdges, edges, (size_t)cap * sizeof(ChExtraEdgeEntry));
    store->extraEdgeCount = count;
}
