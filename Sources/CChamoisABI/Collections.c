/*
 * The storage of Map, Set, WeakMap, and WeakSet objects: the directory that maps a collection id to
 * its table (ChVmState.collCache), the pool of free tables, and the constructors. The operations on one
 * entry are in Dispatch.c (ch_interp_coll_*, ch_coll_add) and in CollectionIndex.swift.
 */
// @ref LLP 0002#collection-directory -- the directory owns the tables, and ids are used again after a collection dies

#include "DispatchABI.h"
#include "include/BigInt.h"

#include <stdlib.h>
#include <string.h>

ChCollTable *ch_coll_table_new(uint32_t kind) {
    ChCollTable *t = (ChCollTable *)calloc(1u, sizeof(ChCollTable));
    if (t != NULL) t->isSet = kind;
    return t;
}

void ch_coll_table_free(ChCollTable *t) {
    if (t == NULL) return;
    free(t->entries);
    free(t->slots);
    free(t->orders);
    free(t);
}

/* ---- Deleted entries (LLP 0002#deleted-entries-of-maps-and-sets) ---- */

static ChCollOrders *ch_coll_orders_new(uint32_t packed, uint64_t tail) {
    ChCollOrders *o = (ChCollOrders *)calloc(1u, sizeof(ChCollOrders) + (size_t)packed * sizeof(uint64_t));
    if (o == NULL) return NULL;
    o->packed = packed;
    o->tail = tail;
    return o;
}

int ch_coll_set_orders(ChCollTable *t, uint32_t packed, uint64_t tail) {
    ChCollOrders *o = NULL;
    if (packed != 0u || tail != 0u) {
        o = ch_coll_orders_new(packed, tail);
        if (o == NULL) return 0;
    }
    free(t->orders);
    t->orders = o;
    return 1;
}

void ch_coll_forget_orders(ChCollTable *t) {
    free(t->orders);
    t->orders = NULL;
}

/* The first position with an order number >= `order`, for a table with `orders`. */
static uint32_t ch_coll_packed_position(ChCollTable *t, uint64_t order) {
    ChCollOrders *o = t->orders;
    if (order >= o->tail) {
        const uint64_t pos = (uint64_t)o->packed + (order - o->tail);
        return pos < t->count ? (uint32_t)pos : t->count;
    }
    /* The first of the packed entries whose number is not below `order`. A walk asks for the entry after
     * the last one, and a new walk for the first one. */
    const uint64_t *numbers = o->numbers;
    uint32_t from = o->lastFound, to = o->packed;
    if (to == 0u || order <= numbers[0]) return 0u;
    if (from + 1u < to && numbers[from] < order && order <= numbers[from + 1u]) {
        o->lastFound = from + 1u;
        return from + 1u;
    }
    from = 1u;
    while (from < to) {
        const uint32_t mid = from + (to - from) / 2u;
        if (numbers[mid] < order) {
            from = mid + 1u;
        } else {
            to = mid;
        }
    }
    if (from < o->packed) o->lastFound = from;
    return from;
}

uint32_t ch_coll_seek_general(ChCollTable *t, uint64_t order) {
    const uint32_t count = t->count;
    uint32_t pos;
    if (t->orders != NULL) {
        pos = ch_coll_packed_position(t, order);
    } else {
        pos = order < count ? (uint32_t)order : count;
    }
    if (pos < t->firstLive) pos = t->firstLive;
    while (pos < count && t->entries[pos].alive == 0u) pos++;
    return pos;
}

/* Moves the live entries to the start of the table. The index is wrong then: only
 * ch_coll_rebuild_index calls this. Returns 0, with nothing changed, when there is no memory. */
static int ch_coll_compact(ChCollTable *t) {
    const uint32_t count = t->count, live = t->liveCount;
    ChCollOrders *orders = NULL;
    if (t->openWalks != 0u) {
        /* A walk can be at each of the entries, so they keep their order numbers. */
        orders = ch_coll_orders_new(live, ch_coll_order(t, count));
        if (orders == NULL) return 0;
    }
    uint32_t n = 0u;
    for (uint32_t pos = t->firstLive; pos < count && n < live; pos++) {
        if (t->entries[pos].alive == 0u) continue;
        if (orders != NULL) orders->numbers[n] = ch_coll_order(t, pos);
        if (n != pos) t->entries[n] = t->entries[pos];
        n++;
    }
    free(t->orders);
    t->orders = orders;
    t->count = n;
    t->liveCount = n;
    t->firstLive = 0u;
    if (t->youngFrom != 0u) t->youngFrom = 1u; /* the entries moved to lower positions */

    /* Give back the memory of a table that is almost empty now. */
    uint32_t cap = t->cap;
    while (cap > CH_COLL_COMPACT_MIN && n < cap / 8u) cap /= 2u;
    if (cap < t->cap) {
        ChCollEntry *entries = (ChCollEntry *)realloc(t->entries, (size_t)cap * sizeof(ChCollEntry));
        if (entries != NULL) {
            t->entries = entries;
            t->cap = cap;
        }
    }
    return 1;
}

int ch_coll_rebuild_index(const ChVmState *vm, ChCollTable *t) {
    /* Room for half as many new entries as there are live ones: with less, a table with a constant
     * number of entries that change would come here often. */
    const uint64_t need = ((uint64_t)t->liveCount + t->liveCount / 2u + 1u) * 2u;
    if (need > (1u << 30)) return 0;
    uint32_t cap = 8u;
    while ((uint64_t)cap < need) cap <<= 1;
    uint32_t *slots = t->slots;
    if (cap != t->slotCount) {
        slots = (uint32_t *)calloc((size_t)cap, sizeof(uint32_t));
        if (slots == NULL) return 0;
    }
    if (t->liveCount < t->count && !ch_coll_compact(t)) {
        if (slots != t->slots) free(slots);
        return 0;
    }
    if (slots != t->slots) {
        free(t->slots);
        t->slots = slots;
        t->slotCount = cap;
    } else {
        memset(slots, 0, (size_t)cap * sizeof(uint32_t));
    }
    const uint32_t mask = cap - 1u;
    const uint32_t n = t->count;
    ChCollEntry *ents = t->entries;
    t->used = n;
    if (t->addressKeys == 0u ||
        (t->validEpoch == vm->gcEpoch && t->majorGCs == vm->majorGCs &&
         (t->youngAddressKeys == 0u || t->minorGCs == vm->minorGCs))) {
        /* No GC moved a key since the last time: all hashes are correct. */
        for (uint32_t pos = 0; pos < n; pos++) {
            uint32_t i = ents[pos].hash & mask;
            while (slots[i] != CH_COLL_EMPTY_SLOT) i = (i + 1u) & mask;
            slots[i] = pos + 1u;
        }
        return 1;
    }
    uint32_t addressKeys = 0u;
    uint32_t young = 0u;
    for (uint32_t pos = 0; pos < n; pos++) {
        uint32_t h = ents[pos].hash;
        if (ents[pos].byAddress != 0) {
            const uint64_t k = ents[pos].key;
            h = ch_aot_coll_mix(k);
            ents[pos].hash = h;
            addressKeys++;
            const uint32_t off = (uint32_t)k;
            if (off >= vm->nurseryStart && off < vm->nurseryEnd) young = 1u;
        }
        uint32_t i = h & mask;
        while (slots[i] != CH_COLL_EMPTY_SLOT) i = (i + 1u) & mask;
        slots[i] = pos + 1u;
    }
    t->addressKeys = addressKeys;
    t->youngAddressKeys = young;
    t->minorGCs = vm->minorGCs;
    t->majorGCs = vm->majorGCs;
    t->validEpoch = vm->gcEpoch;
    return 1;
}

/* Makes a table whose entries are all dead start again at position 0. The index stays as it is. Without
 * memory for the order numbers of the open walks it returns 0, and the dead entries stay. */
static int ch_coll_restart(ChCollTable *t) {
    const uint64_t tail = t->openWalks != 0u ? ch_coll_order(t, t->count) : 0u;
    if (tail != 0u && t->orders != NULL) {
        t->orders->tail = tail;
        t->orders->packed = 0u;
        t->orders->lastFound = 0u;
    } else if ((tail != 0u || t->orders != NULL) && !ch_coll_set_orders(t, 0u, tail)) {
        t->firstLive = t->count;
        return 0;
    }
    t->count = 0u;
    t->firstLive = 0u;
    return 1;
}

void ch_coll_remove(ChVmState *vm, ChCollTable *t, uint32_t pos, uint32_t slot) {
    t->slots[slot] = CH_COLL_DELETED_SLOT;
    ChCollEntry *e = &t->entries[pos];
    if (e->byAddress != 0u && t->addressKeys > 0u) t->addressKeys--;
    e->alive = 0u;
    e->key = CH_ETAG_UNDEFINED;
    e->value = CH_ETAG_UNDEFINED;
    if (--t->liveCount == 0u) {
        (void)ch_coll_restart(t);
        return;
    }
    if (pos == t->firstLive) {
        /* Queues and LRU caches delete the oldest entry, and then ask for the next one. */
        do pos++; while (pos < t->count && t->entries[pos].alive == 0u);
        t->firstLive = pos;
    }
    if (t->count >= CH_COLL_COMPACT_MIN && t->liveCount < t->count / 8u) (void)ch_coll_rebuild_index(vm, t);
}

void ch_coll_remove_at(ChVmState *vm, ChCollTable *t, uint32_t pos) {
    const uint32_t mask = t->slotCount - 1u;
    uint32_t i = t->entries[pos].hash & mask;
    while (t->slots[i] != pos + 1u) i = (i + 1u) & mask;
    ch_coll_remove(vm, t, pos, i);
}

void ch_coll_clear(ChCollTable *t) {
    t->liveCount = 0u;
    if (!ch_coll_restart(t)) {
        const ChCollEntry dead = { CH_ETAG_UNDEFINED, CH_ETAG_UNDEFINED, 0u, 0u, 0u, 0u };
        for (uint32_t pos = 0; pos < t->count; pos++) t->entries[pos] = dead;
    } else if (t->cap > CH_COLL_CLEAR_MAX_CAP) {
        free(t->entries);
        t->entries = NULL;
        t->cap = 0u;
    }
    if (t->slotCount > CH_COLL_CLEAR_MAX_CAP) {
        free(t->slots);
        t->slots = NULL;
        t->slotCount = 0u;
    } else if (t->used != 0u) {
        memset(t->slots, 0, (size_t)t->slotCount * sizeof(uint32_t));
    }
    t->used = 0u;
    t->addressKeys = 0u;
    t->youngAddressKeys = 0u;
    t->validEpoch = 0u;
}

/* Makes the directory large enough for `id`. */
static CH_NOINLINE int ch_coll_directory_grow(ChVmState *vm, uint32_t id) {
    if (id > CH_COLL_MAX_ID) return 0;
    const uint32_t oldSize = vm->collCache != NULL ? vm->collCacheMask + 1u : 0u;
    uint32_t size = oldSize != 0u ? oldSize : CH_COLL_CACHE_SIZE;
    while (size <= id) size *= 2u;
    if (size == oldSize) return 1;
    ChCollCacheEntry *entries = (ChCollCacheEntry *)realloc(vm->collCache, (size_t)size * sizeof(ChCollCacheEntry));
    if (entries == NULL) return 0;
    memset(entries + oldSize, 0, (size_t)(size - oldSize) * sizeof(ChCollCacheEntry));
    vm->collCache = entries;
    vm->collCacheMask = size - 1u;
    if (vm->collNextId == 0u) vm->collNextId = 1u;
    return 1;
}

ChCollTable *ch_coll_create(ChVmState *vm, uint32_t kind, uint32_t owner) {
    uint32_t id = vm->collFreeId;
    if (id == 0u) {
        id = vm->collNextId != 0u ? vm->collNextId : 1u;
        if ((vm->collCache == NULL || id > vm->collCacheMask) && !ch_coll_directory_grow(vm, id)) return NULL;
    }
    ChCollTable *t = vm->collPool;
    if (t != NULL) {
        vm->collPool = t->nextYoung;
        vm->collPoolCount--;
        /* The small arrays of a table from the pool stay. */
        ChCollTable fresh = { .entries = t->entries, .cap = t->cap, .slots = t->slots, .slotCount = t->slotCount, .isSet = kind };
        if (t->slotCount != 0u) memset(t->slots, 0, (size_t)t->slotCount * sizeof(uint32_t));
        *t = fresh;
    } else {
        t = ch_coll_table_new(kind);
        if (t == NULL) return NULL;
        // @ref LLP 0002#collection-table-memory -- an empty collection has memory outside the cage too
        vm->collYoungBytes += sizeof(ChCollTable) + sizeof(ChCollCacheEntry);
    }
    ChCollCacheEntry *e = &vm->collCache[id];
    if (vm->collFreeId != 0u) {
        vm->collFreeId = e->pad;
    } else {
        vm->collNextId = id + 1u;
    }
    e->id = id;
    e->pad = 0u;
    e->table = t;
    t->id = id;
    t->owner = owner;
    /* The owner can be in the nursery, so the next minor GC looks at the table. */
    // @ref LLP 0002#collections-in-minor-gcs -- a new collection that is not in the list keeps a stale owner
    t->inYoungList = 1u;
    t->nextYoung = vm->collYoungHead;
    vm->collYoungHead = t;
    vm->collLive[kind & 3u]++;
    return t;
}

int ch_coll_install(ChVmState *vm, uint32_t id, ChCollTable *t) {
    if (id == 0u || ((vm->collCache == NULL || id > vm->collCacheMask) && !ch_coll_directory_grow(vm, id))) return 0;
    ChCollCacheEntry *e = &vm->collCache[id];
    if (e->id != 0u) return 0;
    e->id = id;
    e->pad = 0u;
    e->table = t;
    t->id = id;
    t->countedCap = 0u;
    t->youngFrom = t->count > 0u ? 1u : 0u;
    t->inYoungList = 1u;
    t->nextYoung = vm->collYoungHead;
    vm->collYoungHead = t;
    vm->collLive[t->isSet & 3u]++;
    return 1;
}

void ch_coll_release(ChVmState *vm, ChCollTable *t) {
    if (t->orders != NULL) ch_coll_forget_orders(t);
    ChCollCacheEntry *e = &vm->collCache[t->id];
    e->id = 0u;
    e->table = NULL;
    e->pad = vm->collFreeId;
    vm->collFreeId = t->id;
    vm->collLive[t->isSet & 3u]--;
    if (vm->collPoolCount >= CH_COLL_POOL_MAX) {
        ch_coll_table_free(t);
        return;
    }
    if (t->cap > CH_COLL_POOL_MAX_CAP) {
        free(t->entries);
        t->entries = NULL;
        t->cap = 0u;
    }
    if (t->slotCount > CH_COLL_POOL_MAX_CAP * 2u) {
        free(t->slots);
        t->slots = NULL;
        t->slotCount = 0u;
    }
    t->nextYoung = vm->collPool;
    vm->collPool = t;
    vm->collPoolCount++;
}

void ch_coll_rebuild_free_ids(ChVmState *vm) {
    vm->collFreeId = 0u;
    vm->collNextId = 1u;
    if (vm->collCache == NULL) return;
    uint32_t last = vm->collCacheMask;
    while (last > 0u && vm->collCache[last].id == 0u) last--;
    vm->collNextId = last + 1u;
    /* Give back the memory of a directory that is almost empty now. */
    uint32_t size = vm->collCacheMask + 1u;
    while (size > CH_COLL_CACHE_SIZE && last < size / 4u) size /= 2u;
    if (size <= vm->collCacheMask) {
        ChCollCacheEntry *entries = (ChCollCacheEntry *)realloc(vm->collCache, (size_t)size * sizeof(ChCollCacheEntry));
        if (entries != NULL) {
            vm->collCache = entries;
            vm->collCacheMask = size - 1u;
        }
    }
    /* The smallest free id is the first one of the list. */
    for (uint32_t id = last; id > 0u; id--) {
        ChCollCacheEntry *e = &vm->collCache[id];
        if (e->id != 0u) continue;
        e->pad = vm->collFreeId;
        vm->collFreeId = id;
    }
}

void ch_coll_trim_pool(ChVmState *vm) {
    while (vm->collPool != NULL) {
        ChCollTable *t = vm->collPool;
        vm->collPool = t->nextYoung;
        ch_coll_table_free(t);
    }
    vm->collPoolCount = 0u;
}

void ch_coll_destroy_all(ChVmState *vm) {
    if (vm->collCache != NULL) {
        for (uint32_t i = 0; i <= vm->collCacheMask; i++) {
            if (vm->collCache[i].id != 0u) ch_coll_table_free(vm->collCache[i].table);
        }
        free(vm->collCache);
    }
    ch_coll_trim_pool(vm);
    vm->collCache = NULL;
    vm->collCacheMask = 0u;
    vm->collNextId = 1u;
    vm->collFreeId = 0u;
    vm->collYoungHead = NULL;
    vm->collCtorReady = 0u;
    memset(vm->collLive, 0, sizeof(vm->collLive));
}

/* Makes room for `n` entries in an empty table, and an index that is large enough for them. */
static void ch_coll_reserve(ChVmState *vm, ChCollTable *t, uint32_t n) {
    if (n == 0u) return;
    if (n > t->cap && n < (1u << 28)) {
        ChCollEntry *entries = (ChCollEntry *)realloc(t->entries, (size_t)n * sizeof(ChCollEntry));
        if (entries == NULL) return;
        // @ref LLP 0002#collection-table-memory -- count each growth, or dead Maps keep their tables until an unrelated GC
        vm->collYoungBytes += (uint64_t)(n - t->cap) * CH_COLL_BYTES_PER_ENTRY;
        t->entries = entries;
        t->cap = n;
    }
    uint32_t slotCount = t->slotCount != 0u ? t->slotCount : 8u;
    while (slotCount < ((uint64_t)n + 1u) * 2u && slotCount < (1u << 29)) slotCount *= 2u;
    if (slotCount > t->slotCount) {
        uint32_t *slots = (uint32_t *)calloc(slotCount, sizeof(uint32_t));
        if (slots == NULL) return;
        free(t->slots);
        t->slots = slots;
        t->slotCount = slotCount;
    }
}

/* The dense storage of the array at `arrOff`: its elements at positions below the result. 0 when the
 * value is no array, or when it can have elements that are not in the storage. */
static inline uint32_t ch_coll_dense_elements(const uint8_t *cage, uint32_t arrOff, ChArrayCell *ac) {
    memcpy(ac, cage + arrOff, sizeof(*ac));
    if (ac->header.kind != CH_CELL_ARRAY || (ac->header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || ac->storage == 0u) return 0u;
    const size_t at = ac->header.aux == CH_ELEM_PACKED_DOUBLE ? offsetof(ChDoubleArrayCell, len) : offsetof(ChSmallValueArrayCell, len);
    uint32_t len;
    memcpy(&len, cage + ac->storage + at, 4);
    return len < ac->header.extra ? len : ac->header.extra;
}

/* Element `i` of the dense storage of `ac`. Returns 0 for a hole. */
static inline int ch_coll_dense_element(const uint8_t *cage, const ChArrayCell *ac, uint32_t i, uint64_t *out) {
    if (ac->header.aux == CH_ELEM_PACKED_DOUBLE) {
        double d;
        memcpy(&d, cage + ac->storage + sizeof(ChDoubleArrayCell) + (size_t)i * 8u, 8);
        *out = ch_f64_to_u64(d);
        return 1;
    }
    uint32_t sv;
    memcpy(&sv, cage + ac->storage + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, 4);
    if (sv == CH_SV_EMPTY) return 0;
    *out = ch_unpack_sv(cage, sv);
    return 1;
}

/* Adds the numbers at the start of the dense storage of `items` to an empty Set with enough room, and
 * returns how many elements they are. The other elements need ch_coll_add. */
static uint32_t ch_coll_add_numbers(ChCollTable *t, const uint8_t *cage, const ChArrayCell *items, uint32_t count) {
    if (t->cap < count || t->slotCount < ((uint64_t)count + 1u) * 2u) return 0u;
    const int isDouble = items->header.aux == CH_ELEM_PACKED_DOUBLE;
    const uint8_t *elems = cage + items->storage + (isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell));
    const uint32_t mask = t->slotCount - 1u;
    uint32_t n = 0u, i = 0u;
    for (; i < count; i++) {
        double d;
        if (isDouble) {
            memcpy(&d, elems + (size_t)i * 8u, 8);
            if (d != d) break;
            if (d == 0.0) d = 0.0; /* SameValueZero: -0 becomes +0 */
        } else {
            uint32_t sv;
            memcpy(&sv, elems + (size_t)i * 4u, 4);
            if ((sv & CH_STAG_MASK) != CH_STAG_SMI) break;
            d = (double)((int32_t)sv >> 3);
        }
        const uint64_t key = ch_f64_to_u64_nonan(d);
        const uint32_t hash = ch_aot_coll_mix(key);
        uint32_t slot = hash & mask;
        while (t->slots[slot] != CH_COLL_EMPTY_SLOT && t->entries[t->slots[slot] - 1u].key != key) slot = (slot + 1u) & mask;
        if (t->slots[slot] != CH_COLL_EMPTY_SLOT) continue;
        const ChCollEntry e = { key, CH_ETAG_UNDEFINED, hash, 1u, 0u, 0u };
        t->entries[n] = e;
        t->slots[slot] = ++n;
    }
    t->count = n;
    t->liveCount = n;
    t->used = n;
    return i;
}

uint32_t ch_coll_add_array(ChVmState *vm, ChCollTable *t, uint32_t arrOff, uint32_t from) {
    const uint8_t *cage = vm->cageBase;
    const int hasValues = t->isSet == CH_COLL_KIND_MAP || t->isSet == CH_COLL_KIND_WEAKMAP;
    ChArrayCell items;
    const uint32_t count = ch_coll_dense_elements(cage, arrOff, &items);
    uint32_t i = from;
    if (from == 0u && t->count == 0u) {
        ch_coll_reserve(vm, t, count);
        if (t->isSet == CH_COLL_KIND_SET) i = ch_coll_add_numbers(t, cage, &items, count);
    }
    for (; i < count; i++) {
        uint64_t key, value = CH_ETAG_UNDEFINED;
        if (!ch_coll_dense_element(cage, &items, i, &key)) break;
        if (hasValues) {
            ChArrayCell entry;
            if (!ch_is_object(key) || ch_as_ptr(key) == 0u || ch_coll_dense_elements(cage, ch_as_ptr(key), &entry) < 2u ||
                !ch_coll_dense_element(cage, &entry, 0u, &key) || !ch_coll_dense_element(cage, &entry, 1u, &value)) {
                break;
            }
        }
        if (!ch_coll_add(vm, t, key, value)) break;
    }
    return i;
}

int ch_coll_copy_entries(ChVmState *vm, ChCollTable *dst, const ChCollTable *src) {
    const uint32_t live = src->liveCount;
    if (live == 0u) return 1;
    if (live > dst->cap) {
        ChCollEntry *entries = (ChCollEntry *)realloc(dst->entries, (size_t)live * sizeof(ChCollEntry));
        if (entries == NULL) return 0;
        // @ref LLP 0002#collection-table-memory -- count each growth, or dead Maps keep their tables until an unrelated GC
        vm->collYoungBytes += (uint64_t)(live - dst->cap) * CH_COLL_BYTES_PER_ENTRY;
        dst->entries = entries;
        dst->cap = live;
    }
    const int compact = src->count == live;
    if (compact) {
        memcpy(dst->entries, src->entries, (size_t)live * sizeof(ChCollEntry));
    } else {
        uint32_t n = 0u;
        for (uint32_t i = src->firstLive; i < src->count; i++) {
            if (src->entries[i].alive != 0u) dst->entries[n++] = src->entries[i];
        }
    }
    dst->count = live;
    dst->liveCount = live;
    /* The first entry that can point into the nursery. An incremental marking cycle looks at all entries. */
    if (vm->barrierLimit > vm->nurseryEnd) {
        dst->youngFrom = 1u;
    } else {
        dst->youngFrom = src->youngFrom == 0u || compact ? src->youngFrom : 1u;
    }
    /* The copy has the same address hashes, so the same GC makes them old. */
    dst->addressKeys = src->addressKeys;
    dst->youngAddressKeys = src->youngAddressKeys;
    dst->minorGCs = src->minorGCs;
    dst->majorGCs = src->majorGCs;
    dst->validEpoch = src->validEpoch;
    if (compact && src->used == live) {
        /* The entries have the same positions, and the index has no deleted slots: copy it too. */
        uint32_t *slots = dst->slots;
        if (dst->slotCount != src->slotCount) {
            slots = (uint32_t *)malloc((size_t)src->slotCount * sizeof(uint32_t));
            if (slots != NULL) {
                free(dst->slots);
                dst->slots = slots;
                dst->slotCount = src->slotCount;
            }
        }
        if (slots != NULL) {
            memcpy(slots, src->slots, (size_t)src->slotCount * sizeof(uint32_t));
            dst->used = live;
            return 1;
        }
    }
    if (ch_coll_rebuild_index(vm, dst)) return 1;
    dst->count = 0u;
    dst->liveCount = 0u;
    dst->addressKeys = 0u;
    return 0;
}

int ch_coll_construct(ChVmState *vm, uint32_t kind, uint32_t ctorOff, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    uint32_t isSet, proto, cap;
    if (kind == CH_NATIVE_FAST_MAP_CTOR) {
        isSet = CH_COLL_KIND_MAP;
        proto = vm->mapProto;
        cap = CH_COLL_MAP_INLINE_CAP;
    } else if (kind == CH_NATIVE_FAST_SET_CTOR) {
        isSet = CH_COLL_KIND_SET;
        proto = vm->setProto;
        cap = CH_COLL_SET_INLINE_CAP;
    } else {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    ChNativeFnCell ctor;
    memcpy(&ctor, cage + ctorOff, sizeof(ctor));
    if (ctor.proto != proto) return 0; /* the constructor of a different realm */
    if (vm->collCtorReady == 0u || proto == 0u || vm->collShape == 0u || vm->collYoungBytes > vm->collYoungLimit) return 0;

    const uint64_t items = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
    const int isEmpty = items == CH_ETAG_UNDEFINED || items == CH_ETAG_NULL;
    uint32_t arrOff = 0u;
    const ChCollTable *src = NULL;
    if (!isEmpty) {
        const uint32_t itemsOff = ch_is_object(items) ? ch_as_ptr(items) : 0u;
        if (itemsOff == 0u || !ch_coll_adder_is_intrinsic(vm, isSet)) return 0;
        if (ch_array_iterates_intrinsically(vm, itemsOff)) {
            arrOff = itemsOff;
        } else if (ch_coll_iterates_intrinsically(vm, items, isSet)) {
            uint32_t idSv;
            memcpy(&idSv, cage + itemsOff + sizeof(ChObjectCell), 4);
            const uint32_t id = idSv >> 3;
            if (id > vm->collCacheMask || vm->collCache[id].id != id || id == 0u) return 0;
            src = vm->collCache[id].table;
            if (src->isSet != isSet) return 0;
        } else {
            return 0;
        }
    }

    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + size > vm->nurseryEnd || off + size < off) return 0;
    ChCollTable *t = ch_coll_create(vm, isSet, off);
    if (t == NULL) return 0;
    vm->nurseryPtr = off + size;
    const ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, vm->collShape }, 0u, proto };
    memcpy(cage + off, &oc, sizeof(oc));
    ch_fill_undefined_slots(cage + off + sizeof(ChObjectCell), cap);
    const uint32_t idSv = (t->id << 3) | CH_STAG_SMI;
    memcpy(cage + off + sizeof(ChObjectCell), &idSv, 4);
    if (arrOff != 0u) {
        ChCellHeader arr;
        memcpy(&arr, cage + arrOff, sizeof(arr));
        /* No script code ran, so Swift can start again with a different object. This one is garbage. */
        if (ch_coll_add_array(vm, t, arrOff, 0u) < arr.extra) return 0;
    } else if (src != NULL && !ch_coll_copy_entries(vm, t, src)) {
        return 0;
    }
    *outRet = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}

ChCollTable *ch_coll_table_clone(const ChCollTable *src) {
    ChCollTable *dst = ch_coll_table_new(src->isSet);
    if (dst == NULL) return NULL;
    if (src->count > 0u && src->entries != NULL) {
        uint32_t cap = src->count < 8u ? 8u : src->count;
        ChCollEntry *ents = (ChCollEntry *)malloc((size_t)cap * sizeof(ChCollEntry));
        if (ents == NULL) {
            ch_coll_table_free(dst);
            return NULL;
        }
        memcpy(ents, src->entries, (size_t)src->count * sizeof(ChCollEntry));
        dst->entries = ents;
        dst->cap = cap;
    }
    if (src->slotCount > 0u && src->slots != NULL) {
        uint32_t *slots = (uint32_t *)malloc((size_t)src->slotCount * sizeof(uint32_t));
        if (slots == NULL) {
            ch_coll_table_free(dst);
            return NULL;
        }
        memcpy(slots, src->slots, (size_t)src->slotCount * sizeof(uint32_t));
        dst->slots = slots;
        dst->slotCount = src->slotCount;
    }
    dst->count = src->count;
    dst->used = src->used;
    dst->liveCount = src->liveCount;
    dst->addressKeys = src->addressKeys;
    dst->youngAddressKeys = 0u;
    dst->minorGCs = UINT32_MAX;
    dst->majorGCs = UINT32_MAX;
    dst->validEpoch = 0u;
    dst->isSet = src->isSet;
    dst->id = src->id;
    dst->owner = src->owner;
    dst->firstLive = src->firstLive;
    dst->openWalks = src->openWalks;
    if (src->orders != NULL) {
        const uint32_t packed = src->orders->packed;
        if (!ch_coll_set_orders(dst, packed, src->orders->tail)) {
            ch_coll_table_free(dst);
            return NULL;
        }
        if (packed > 0u && dst->orders != NULL) {
            memcpy((uint8_t *)(dst->orders + 1), (const uint8_t *)(src->orders + 1), (size_t)packed * sizeof(uint64_t));
        }
    }
    return dst;
}

/* ---- ES2025 Set Operations C Fast Path (CH_NATIVE_FAST_SET_OP) ---- */

static inline int ch_coll_read_obj_slot(const uint8_t *cage, uint32_t objOff, uint32_t slot, uint32_t *outSv) {
    ChObjectCell oc;
    memcpy(&oc, cage + objOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT) return 0;
    if (slot < oc.header.aux) {
        memcpy(outSv, cage + objOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4u);
        return 1;
    }
    if (oc.overflow == 0u) return 0;
    ChSmallValueArrayCell ov;
    memcpy(&ov, cage + oc.overflow, sizeof(ov));
    const uint32_t idx = slot - oc.header.aux;
    if (idx >= ov.header.extra) return 0;
    memcpy(outSv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)idx * 4u, 4u);
    return 1;
}

static ChCollTable *ch_coll_plain_set_table(const ChVmState *vm, uint64_t val, int requireSetProto) {
    if (!ch_is_object(val) || vm->collCache == NULL || vm->collShape == 0u) return NULL;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return NULL;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + off, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->collShape || oc.header.aux == 0u) return NULL;
    if (requireSetProto && oc.proto != vm->setProto) return NULL;
    uint32_t idSv;
    memcpy(&idSv, cage + off + sizeof(ChObjectCell), 4u);
    if ((idSv & CH_STAG_MASK) != CH_STAG_SMI) return NULL;
    const int32_t cid = ((int32_t)idSv) >> 3;
    if (cid <= 0) return NULL;
    const ChCollCacheEntry *ce = &vm->collCache[(uint32_t)cid & vm->collCacheMask];
    if (ce->id != (uint32_t)cid || ce->table == NULL || ce->table->isSet != CH_COLL_KIND_SET) return NULL;
    return ce->table;
}

/* Verifies that `other` is a plain native Set whose GetSetRecord(other) (`size`, `has`, `keys`),
 * %SetIteratorPrototype%.next, and IteratorClose prototype chain are all completely pristine. */
static ChCollTable *ch_coll_pristine_other_set(const ChVmState *vm, uint64_t otherVal) {
    if (vm->setProto == 0u || vm->setProtoPristineShape == 0u ||
        vm->setProtoSizeSlot == UINT32_MAX || vm->setProtoHasSlot == UINT32_MAX ||
        vm->setProtoKeysSlot == UINT32_MAX || vm->setSizeGetterId == CH_NO_ACCESSOR_FN ||
        vm->defaultSetValuesFn == 0u || vm->setIterProto == 0u ||
        vm->setIterProtoPristineShape == 0u || vm->setIterProtoNextSlot == UINT32_MAX ||
        vm->iteratorProto == 0u || vm->pristineIteratorProtoShape == 0u ||
        vm->objectProto == 0u || vm->pristineObjectProtoShape == 0u) {
        return NULL;
    }
    ChCollTable *other = ch_coll_plain_set_table(vm, otherVal, 1);
    if (other == NULL) return NULL;

    const uint8_t *cage = vm->cageBase;
    ChObjectCell sp;
    memcpy(&sp, cage + vm->setProto, sizeof(sp));
    if (sp.header.kind != CH_CELL_OBJECT || sp.header.extra != vm->setProtoPristineShape) return NULL;

    uint32_t sizeSv = 0u, hasSv = 0u, keysSv = 0u;
    if (!ch_coll_read_obj_slot(cage, vm->setProto, vm->setProtoSizeSlot, &sizeSv) ||
        !ch_coll_read_obj_slot(cage, vm->setProto, vm->setProtoHasSlot, &hasSv) ||
        !ch_coll_read_obj_slot(cage, vm->setProto, vm->setProtoKeysSlot, &keysSv)) {
        return NULL;
    }
    if ((sizeSv & CH_STAG_MASK) != CH_STAG_OBJECT || (sizeSv & ~7u) == 0u) return NULL;
    ChAccessorCell acc;
    memcpy(&acc, cage + (sizeSv & ~7u), sizeof(acc));
    if (acc.header.kind != CH_CELL_ACCESSOR || (acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0u ||
        acc.getterFnId != vm->setSizeGetterId) {
        return NULL;
    }

    if ((hasSv & CH_STAG_MASK) != CH_STAG_OBJECT || (hasSv & ~7u) == 0u) return NULL;
    ChCellHeader hasHdr;
    memcpy(&hasHdr, cage + (hasSv & ~7u), sizeof(hasHdr));
    if (hasHdr.kind != CH_CELL_NATIVE_FN || (hasHdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
        hasHdr.aux != CH_NATIVE_FAST_SET_HAS) {
        return NULL;
    }
    if (ch_unpack_sv(cage, keysSv) != vm->defaultSetValuesFn) return NULL;

    ChObjectCell sip, ip, op;
    memcpy(&sip, cage + vm->setIterProto, sizeof(sip));
    if (sip.header.kind != CH_CELL_OBJECT || sip.header.extra != vm->setIterProtoPristineShape ||
        sip.proto != vm->iteratorProto || vm->setIterProtoNextSlot >= sip.header.aux) {
        return NULL;
    }
    uint32_t nextSv;
    memcpy(&nextSv, cage + vm->setIterProto + sizeof(ChObjectCell) + (size_t)vm->setIterProtoNextSlot * 4u, 4u);
    if ((nextSv & CH_STAG_MASK) != CH_STAG_OBJECT || (nextSv & ~7u) == 0u) return NULL;
    ChCellHeader nextHdr;
    memcpy(&nextHdr, cage + (nextSv & ~7u), sizeof(nextHdr));
    if (nextHdr.kind != CH_CELL_NATIVE_FN || (nextHdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ||
        nextHdr.aux != CH_NATIVE_FAST_SET_ITER_NEXT) {
        return NULL;
    }
    memcpy(&ip, cage + vm->iteratorProto, sizeof(ip));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    if (ip.header.kind != CH_CELL_OBJECT || ip.header.extra != vm->pristineIteratorProtoShape ||
        ip.proto != vm->objectProto || op.header.kind != CH_CELL_OBJECT ||
        op.header.extra != vm->pristineObjectProtoShape || op.proto != 0u) {
        return NULL;
    }
    return other;
}

static inline int ch_coll_ensure_fresh(const ChVmState *vm, ChCollTable *t) {
    if (t->addressKeys == 0u || t->validEpoch == vm->gcEpoch) return 1;
    if (t->majorGCs != vm->majorGCs || (t->youngAddressKeys != 0u && t->minorGCs != vm->minorGCs)) {
        return ch_coll_rebuild_index(vm, t);
    }
    t->minorGCs = vm->minorGCs;
    t->validEpoch = vm->gcEpoch;
    return 1;
}

static inline int ch_coll_str_bytes(const uint8_t *cage, uint64_t val, const uint8_t **outPtr, uint32_t *outLen) {
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader h;
    memcpy(&h, cage + off, sizeof(h));
    *outLen = h.extra;
    if (h.kind == CH_CELL_STRING_INLINE) {
        *outPtr = cage + off + sizeof(ChStringInlineCell);
        return 1;
    }
    if (h.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ec;
        memcpy(&ec, cage + off, sizeof(ec));
        if (ec.ptr == NULL && h.extra != 0u) return 0;
        *outPtr = ec.ptr;
        return 1;
    }
    return 0;
}

static inline int ch_coll_keys_eq_any(const uint8_t *cage, uint64_t a, uint64_t b) {
    if (a == b) return 1;
    if (ch_is_string(a) && ch_is_string(b)) {
        const uint8_t *pa = NULL, *pb = NULL;
        uint32_t la = 0u, lb = 0u;
        if (!ch_coll_str_bytes(cage, a, &pa, &la) || !ch_coll_str_bytes(cage, b, &pb, &lb) || la != lb) return 0;
        return la == 0u || memcmp(pa, pb, la) == 0;
    }
    if (ch_is_number(a) && ch_is_number(b)) {
        const double x = ch_u64_to_f64(a), y = ch_u64_to_f64(b);
        return x == y || (x != x && y != y);
    }
    if (ch_is_cell(a) && ch_is_cell(b)) {
        return ch_bigint_equals(cage, a, b);
    }
    return 0;
}

static inline int64_t ch_coll_find_hashed(const uint8_t *cage, const ChCollTable *t, uint64_t key, uint32_t hash, uint32_t *outSlot) {
    if (t->slotCount == 0u || t->liveCount == 0u) return -1;
    const uint32_t mask = t->slotCount - 1u;
    const uint32_t *slots = t->slots;
    const ChCollEntry *entries = t->entries;
    uint32_t i = hash & mask;
    for (;;) {
        const uint32_t s = slots[i];
        if (s == CH_COLL_EMPTY_SLOT) return -1;
        if (s != CH_COLL_DELETED_SLOT) {
            const ChCollEntry *e = &entries[s - 1u];
            if (e->hash == hash && ch_coll_keys_eq_any(cage, e->key, key)) {
                if (outSlot != NULL) *outSlot = i;
                return (int64_t)(s - 1u);
            }
        }
        i = (i + 1u) & mask;
    }
}

static int ch_coll_alloc_nursery_set(ChVmState *vm, uint64_t *outObj, ChCollTable **outTable) {
    if (vm->gcStress != 0 || vm->collCtorReady == 0u || vm->setProto == 0u ||
        vm->collShape == 0u || vm->collYoungBytes > vm->collYoungLimit) {
        return 0;
    }
    const uint32_t cap = CH_COLL_SET_INLINE_CAP;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + size > vm->nurseryEnd || off + size < off) return 0;
    ChCollTable *t = ch_coll_create(vm, CH_COLL_KIND_SET, off);
    if (t == NULL) return 0;
    vm->nurseryPtr = off + size;
    uint8_t *cage = vm->cageBase;
    const ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, vm->collShape }, 0u, vm->setProto };
    memcpy(cage + off, &oc, sizeof(oc));
    ch_fill_undefined_slots(cage + off + sizeof(ChObjectCell), cap);
    const uint32_t idSv = (t->id << 3) | CH_STAG_SMI;
    memcpy(cage + off + sizeof(ChObjectCell), &idSv, 4u);
    *outObj = CH_PTAG_OBJECT | (uint64_t)off;
    *outTable = t;
    return 1;
}

int ch_coll_set_op_fast(
    ChVmState *vm,
    uint32_t subOp,
    uint64_t thisVal,
    const uint64_t *args,
    uint32_t argc,
    uint64_t *out
) {
    if (argc == 0u) return 0;
    ChCollTable *a = ch_coll_plain_set_table(vm, thisVal, 0);
    if (a == NULL) return 0;
    ChCollTable *b = ch_coll_pristine_other_set(vm, args[0]);
    if (b == NULL) return 0;

    if (!ch_coll_ensure_fresh(vm, a)) return 0;
    if (b != a && !ch_coll_ensure_fresh(vm, b)) return 0;

    const uint8_t *cage = vm->cageBase;

    switch (subOp) {
    case CH_SET_OP_IS_SUBSET_OF: {
        if (a == b) { *out = CH_ETAG_TRUE; return 1; }
        if (a->liveCount > b->liveCount) { *out = CH_ETAG_FALSE; return 1; }
        for (uint32_t i = a->firstLive; i < a->count; i++) {
            const ChCollEntry e = a->entries[i];
            if (e.alive == 0u) continue;
            if (ch_coll_find_hashed(cage, b, e.key, e.hash, NULL) < 0) {
                *out = CH_ETAG_FALSE;
                return 1;
            }
        }
        *out = CH_ETAG_TRUE;
        return 1;
    }
    case CH_SET_OP_IS_SUPERSET_OF: {
        if (a == b) { *out = CH_ETAG_TRUE; return 1; }
        if (a->liveCount < b->liveCount) { *out = CH_ETAG_FALSE; return 1; }
        for (uint32_t i = b->firstLive; i < b->count; i++) {
            const ChCollEntry e = b->entries[i];
            if (e.alive == 0u) continue;
            if (ch_coll_find_hashed(cage, a, e.key, e.hash, NULL) < 0) {
                *out = CH_ETAG_FALSE;
                return 1;
            }
        }
        *out = CH_ETAG_TRUE;
        return 1;
    }
    case CH_SET_OP_IS_DISJOINT_FROM: {
        if (a == b) {
            *out = a->liveCount == 0u ? CH_ETAG_TRUE : CH_ETAG_FALSE;
            return 1;
        }
        const ChCollTable *small = a->liveCount <= b->liveCount ? a : b;
        const ChCollTable *large = small == a ? b : a;
        for (uint32_t i = small->firstLive; i < small->count; i++) {
            const ChCollEntry e = small->entries[i];
            if (e.alive == 0u) continue;
            if (ch_coll_find_hashed(cage, large, e.key, e.hash, NULL) >= 0) {
                *out = CH_ETAG_FALSE;
                return 1;
            }
        }
        *out = CH_ETAG_TRUE;
        return 1;
    }
    case CH_SET_OP_UNION: {
        uint64_t resObj = 0u;
        ChCollTable *res = NULL;
        if (!ch_coll_alloc_nursery_set(vm, &resObj, &res)) return 0;
        if (!ch_coll_copy_entries(vm, res, a)) return 0;
        if (b != a) {
            for (uint32_t i = b->firstLive; i < b->count; i++) {
                const ChCollEntry e = b->entries[i];
                if (e.alive == 0u) continue;
                if (ch_coll_find_hashed(cage, res, e.key, e.hash, NULL) < 0) {
                    if (!ch_coll_append(vm, res, e.key, e.hash, (int)e.byAddress, CH_ETAG_UNDEFINED)) return 0;
                }
            }
        }
        *out = resObj;
        return 1;
    }
    case CH_SET_OP_INTERSECTION: {
        uint64_t resObj = 0u;
        ChCollTable *res = NULL;
        if (!ch_coll_alloc_nursery_set(vm, &resObj, &res)) return 0;
        if (a == b) {
            if (!ch_coll_copy_entries(vm, res, a)) return 0;
            *out = resObj;
            return 1;
        }
        /* Match ES2025 iteration order: iterate `this` when a.size <= b.size, else iterate `other`. */
        const ChCollTable *iterTbl = a->liveCount <= b->liveCount ? a : b;
        const ChCollTable *probeTbl = iterTbl == a ? b : a;
        if (iterTbl->liveCount > 0u && probeTbl->liveCount > 0u) {
            for (uint32_t i = iterTbl->firstLive; i < iterTbl->count; i++) {
                const ChCollEntry e = iterTbl->entries[i];
                if (e.alive == 0u) continue;
                if (ch_coll_find_hashed(cage, probeTbl, e.key, e.hash, NULL) >= 0) {
                    if (!ch_coll_append(vm, res, e.key, e.hash, (int)e.byAddress, CH_ETAG_UNDEFINED)) return 0;
                }
            }
        }
        *out = resObj;
        return 1;
    }
    case CH_SET_OP_DIFFERENCE: {
        uint64_t resObj = 0u;
        ChCollTable *res = NULL;
        if (!ch_coll_alloc_nursery_set(vm, &resObj, &res)) return 0;
        if (a == b || a->liveCount == 0u) {
            *out = resObj;
            return 1;
        }
        if (b->liveCount == 0u) {
            if (!ch_coll_copy_entries(vm, res, a)) return 0;
            *out = resObj;
            return 1;
        }
        if (a->liveCount <= b->liveCount) {
            for (uint32_t i = a->firstLive; i < a->count; i++) {
                const ChCollEntry e = a->entries[i];
                if (e.alive == 0u) continue;
                if (ch_coll_find_hashed(cage, b, e.key, e.hash, NULL) < 0) {
                    if (!ch_coll_append(vm, res, e.key, e.hash, (int)e.byAddress, CH_ETAG_UNDEFINED)) return 0;
                }
            }
        } else {
            if (!ch_coll_copy_entries(vm, res, a)) return 0;
            for (uint32_t i = b->firstLive; i < b->count; i++) {
                const ChCollEntry e = b->entries[i];
                if (e.alive == 0u) continue;
                uint32_t slot = 0u;
                const int64_t pos = ch_coll_find_hashed(cage, res, e.key, e.hash, &slot);
                if (pos >= 0) ch_coll_remove(vm, res, (uint32_t)pos, slot);
            }
        }
        *out = resObj;
        return 1;
    }
    case CH_SET_OP_SYMMETRIC_DIFFERENCE: {
        uint64_t resObj = 0u;
        ChCollTable *res = NULL;
        if (!ch_coll_alloc_nursery_set(vm, &resObj, &res)) return 0;
        if (a == b) {
            *out = resObj;
            return 1;
        }
        if (!ch_coll_copy_entries(vm, res, a)) return 0;
        /* Since `b` is a native Set with unique normalized entries, membership in `res`
         * is identical to membership in `a`. */
        for (uint32_t i = b->firstLive; i < b->count; i++) {
            const ChCollEntry e = b->entries[i];
            if (e.alive == 0u) continue;
            uint32_t slot = 0u;
            const int64_t pos = ch_coll_find_hashed(cage, res, e.key, e.hash, &slot);
            if (pos >= 0) {
                ch_coll_remove(vm, res, (uint32_t)pos, slot);
            } else {
                if (!ch_coll_append(vm, res, e.key, e.hash, (int)e.byAddress, CH_ETAG_UNDEFINED)) return 0;
            }
        }
        *out = resObj;
        return 1;
    }
    default:
        return 0;
    }
}
