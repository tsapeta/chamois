/*
 * The shared shapes of a VM and their properties. See include/ShapeStore.h.
 *
 * The properties of all shared shapes are in one block of 8-byte words: one table of entries for each chain of
 * shapes, in insertion order. A shape sees a prefix of one table, and the shapes on one chain of adds share the table:
 * an add to the shape that sees the whole table appends to it. Only an add to another shape of the chain, a delete, or
 * a change of attributes copies the entries. A table with more than CH_PROP_LINEAR_LIMIT entries has a hash index.
 *
 * A table that grows moves to a larger range of words, and its old range goes to a free list. So a pointer into the
 * block is valid only until the next change. The block holds no pointers, so a checkpoint copies it with memcpy.
 */
// @ref LLP 0003#shared-property-store -- the layout of the block, and what a checkpoint copies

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

/* ---- Shapes ---- */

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

/* ---- The store ---- */

ChShapeStore *ch_shape_store_new(void) {
    ChShapeStore *store = (ChShapeStore *)ch_shape_check(calloc(1u, sizeof(ChShapeStore)));
    store->watchedAtom = store->symPrimAtom = store->lazyPropsAtom = CH_SHAPE_NONE;
    store->wordCap = 8192u;
    store->words = (uint8_t *)ch_shape_check(malloc((size_t)store->wordCap * 8u));
    store->wordCount = 1u; /* offset 0 means "none" */
    store->tableCap = 1024u;
    store->tables = (ChPropTable *)ch_shape_check(malloc((size_t)store->tableCap * sizeof(ChPropTable)));
    return store;
}

void ch_shape_store_free(ChShapeStore *store) {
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
