/*
 * The storage of Map, Set, WeakMap, and WeakSet objects: the directory that maps a collection id to
 * its table (ChVmState.collCache), and the pool of free tables. The operations on the entries are in
 * Dispatch.c (ch_interp_coll_*) and in CollectionIndex.swift.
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

int ch_coll_construct_empty(ChVmState *vm, uint32_t kind, uint32_t ctorOff, const uint64_t *args, uint32_t argc, uint64_t *outRet) {
    uint32_t collKind, proto, cap;
    if (kind == CH_NATIVE_FAST_MAP_CTOR) {
        collKind = CH_COLL_KIND_MAP;
        proto = vm->mapProto;
        cap = CH_COLL_MAP_INLINE_CAP;
    } else if (kind == CH_NATIVE_FAST_SET_CTOR) {
        collKind = CH_COLL_KIND_SET;
        proto = vm->setProto;
        cap = CH_COLL_SET_INLINE_CAP;
    } else {
        return 0;
    }
    uint8_t *cage = vm->cageBase;
    ChNativeFnCell ctor;
    memcpy(&ctor, cage + ctorOff, sizeof(ctor));
    if (ctor.proto != proto) return 0; /* the constructor of a different realm */
    if (argc > 0u && args[0] != CH_ETAG_UNDEFINED && args[0] != CH_ETAG_NULL) return 0;
    if (vm->collCtorReady == 0u || proto == 0u || vm->collShape == 0u || vm->collYoungBytes > vm->collYoungLimit) return 0;
    const uint32_t size = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t off = vm->nurseryPtr;
    if (off + size > vm->nurseryEnd || off + size < off) return 0;
    const ChCollTable *t = ch_coll_create(vm, collKind, off);
    if (t == NULL) return 0;
    vm->nurseryPtr = off + size;
    const ChObjectCell oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)cap, vm->collShape }, 0u, proto };
    memcpy(cage + off, &oc, sizeof(oc));
    ch_fill_undefined_slots(cage + off + sizeof(ChObjectCell), cap);
    const uint32_t idSv = (t->id << 3) | CH_STAG_SMI;
    memcpy(cage + off + sizeof(ChObjectCell), &idSv, 4);
    *outRet = CH_PTAG_OBJECT | (uint64_t)off;
    return 1;
}
