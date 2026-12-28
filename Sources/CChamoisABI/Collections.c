/*
 * The storage of Map, Set, WeakMap, and WeakSet objects: the directory that maps a collection id to
 * its table (ChVmState.collCache), the pool of free tables, and the constructors. The operations on one
 * entry are in Dispatch.c (ch_interp_coll_*, ch_coll_add) and in CollectionIndex.swift.
 */
// @ref LLP 0002#collection-directory -- the directory owns the tables, and ids are used again after a collection dies

#include "DispatchABI.h"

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
    free(t);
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
        for (uint32_t i = 0; i < src->count; i++) {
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
