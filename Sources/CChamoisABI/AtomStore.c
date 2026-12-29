/*
 * The atoms of a VM. See include/AtomStore.h.
 *
 * The names are in one block of bytes, and `metas` has the offset, the length, and the hash of each name. The hash
 * table has open addressing (0 = empty), and its size is a power of two. The low bits of a bucket (as many as the size
 * has) hold the atom + 1, and the other bits hold the same bits of the hash, so a lookup reads the text of an atom
 * only when these bits are equal. The low bits of the hash select the first bucket.
 */

#include "include/AtomStore.h"
#include "include/ChamoisPlatform.h"

#include <stdlib.h>
#include <string.h>

/* The memory comes from the system in pages that use no memory before the first write. */
#define CH_ATOM_FIRST_BYTES (2u * 1024u * 1024u)
#define CH_ATOM_FIRST_METAS 65536u
#define CH_ATOM_PAGE        16384u

static void *ch_atom_alloc(size_t *size, size_t *mapped) {
    *size = (*size + CH_ATOM_PAGE - 1u) & ~(size_t)(CH_ATOM_PAGE - 1u);
    void *p = ch_vm_alloc(*size);
    *mapped = p != NULL ? *size : 0u;
    if (p == NULL) p = malloc(*size);
    if (p == NULL) abort(); /* no VM can run without its atoms */
    return p;
}

static void ch_atom_release(void *p, size_t mapped) {
    if (mapped != 0u) {
        ch_vm_free(p, mapped);
    } else {
        free(p);
    }
}

static void ch_atom_reserve_bytes(ChAtomStore *store, size_t needed) {
    if (needed <= store->byteCap) return;
    size_t cap = store->byteCap == 0u ? CH_ATOM_FIRST_BYTES : store->byteCap, mapped;
    while (cap < needed) cap *= 2u;
    uint8_t *bytes = (uint8_t *)ch_atom_alloc(&cap, &mapped);
    if (store->bytes != NULL) {
        memcpy(bytes, store->bytes, store->byteCount);
        ch_atom_release(store->bytes, store->bytesMapped);
    }
    store->bytes = bytes;
    store->byteCap = cap;
    store->bytesMapped = mapped;
}

static void ch_atom_reserve_metas(ChAtomStore *store, uint32_t needed) {
    if (needed <= store->metaCap) return;
    size_t cap = store->metaCap == 0u ? CH_ATOM_FIRST_METAS : (size_t)store->metaCap * 2u, mapped;
    if (cap < needed) cap = needed;
    size_t size = cap * sizeof(ChAtomMeta);
    ChAtomMeta *metas = (ChAtomMeta *)ch_atom_alloc(&size, &mapped);
    if (store->metas != NULL) {
        memcpy(metas, store->metas, (size_t)store->count * sizeof(ChAtomMeta));
        ch_atom_release(store->metas, store->metasMapped);
    }
    store->metas = metas;
    store->metaCap = (uint32_t)(size / sizeof(ChAtomMeta));
    store->metasMapped = mapped;
}

static uint32_t *ch_atom_new_buckets(uint32_t cap) {
    uint32_t *buckets = (uint32_t *)malloc((size_t)cap * sizeof(uint32_t));
    if (buckets == NULL) abort();
    return buckets;
}

/* ---- Hashes ---- */

static inline uint32_t ch_atom_hash_ascii(const uint8_t *bytes, size_t len, uint64_t *orAll) {
    const uint64_t k = 0x9E3779B97F4A7C15ull;
    uint64_t h = (uint64_t)len * k, all = 0u;
    if (len >= 8u) {
        uint64_t w;
        for (size_t i = 0; i + 8u < len; i += 8u) {
            memcpy(&w, bytes + i, 8);
            all |= w;
            h = (h ^ w) * k;
            h ^= h >> 32;
        }
        /* The last 8 bytes. They can overlap the bytes before. */
        memcpy(&w, bytes + len - 8u, 8);
        all |= w;
        h ^= w;
    } else if (len >= 4u) {
        uint32_t lo, hi;
        memcpy(&lo, bytes, 4);
        memcpy(&hi, bytes + len - 4u, 4);
        all = (uint64_t)lo | ((uint64_t)hi << 32);
        h ^= all;
    } else if (len > 0u) {
        all = (uint64_t)bytes[0] | ((uint64_t)bytes[len >> 1] << 8) | ((uint64_t)bytes[len - 1u] << 16);
        h ^= all;
    }
    h = (h ^ (h >> 29)) * 0xBF58476D1CE4E5B9ull;
    h ^= h >> 32;
    *orAll = all;
    return (uint32_t)h;
}

uint32_t ch_atom_hash(const uint8_t *bytes, size_t len) {
    uint64_t orAll;
    return ch_atom_hash_ascii(bytes, len, &orAll);
}

void ch_atom_fill_buckets(uint32_t *buckets, uint32_t cap, const ChAtomMeta *metas, uint32_t count) {
    memset(buckets, 0, (size_t)cap * sizeof(uint32_t));
    const uint32_t mask = cap - 1u;
    for (uint32_t atom = 0; atom < count; atom++) {
        uint32_t h = metas[atom].hash & mask;
        while (buckets[h] != 0u) h = (h + 1u) & mask;
        buckets[h] = (metas[atom].hash & ~mask) | (atom + 1u);
    }
}

/* ---- Lookups ---- */

/* The atom + 1, or 0 and the first empty bucket of the probe sequence in *bucket. */
static inline uint32_t ch_atom_probe(const ChAtomStore *store, const uint8_t *bytes, size_t len, uint32_t hash, uint32_t *bucket) {
    const uint32_t mask = store->bucketCap - 1u, tag = hash & ~mask;
    for (uint32_t h = hash & mask;; h = (h + 1u) & mask) {
        const uint32_t entry = store->buckets[h];
        if (entry == 0u) {
            *bucket = h;
            return 0u;
        }
        if ((entry & ~mask) != tag) continue;
        const ChAtomMeta *m = &store->metas[(entry & mask) - 1u];
        if (m->hash == hash && CH_ATOM_LEN(m) == len && (len == 0u || memcmp(store->bytes + m->off, bytes, len) == 0)) {
            return entry & mask;
        }
    }
}

uint32_t ch_atom_find(const ChAtomStore *store, const uint8_t *bytes, size_t len) {
    uint32_t bucket;
    const uint32_t found = ch_atom_probe(store, bytes, len, ch_atom_hash(bytes, len), &bucket);
    return found == 0u ? 0u : found - 1u;
}

uint32_t ch_atom_intern(ChAtomStore *store, const uint8_t *bytes, size_t len) {
    uint64_t orAll;
    uint32_t bucket;
    const uint32_t hash = ch_atom_hash_ascii(bytes, len, &orAll);
    const uint32_t found = ch_atom_probe(store, bytes, len, hash, &bucket);
    if (found != 0u) return found - 1u;
    /* The offsets have 32 bits, and the lengths have 31 bits. */
    if (len > 0x7fffffffu || store->byteCount + len > UINT32_MAX) abort();
    ch_atom_reserve_bytes(store, store->byteCount + len);
    ch_atom_reserve_metas(store, store->count + 1u);
    const uint32_t atom = store->count++;
    const int isAscii = (orAll & 0x8080808080808080ull) == 0u;
    store->metas[atom] = (ChAtomMeta){(uint32_t)store->byteCount, (uint32_t)len | (isAscii ? 0x80000000u : 0u), hash};
    if (len > 0u) memcpy(store->bytes + store->byteCount, bytes, len);
    store->byteCount += len;
    if ((uint64_t)store->count * 10u >= (uint64_t)store->bucketCap * 7u) {
        uint32_t *buckets = ch_atom_new_buckets(store->bucketCap * 2u);
        free(store->buckets);
        store->buckets = buckets;
        store->bucketCap *= 2u;
        ch_atom_fill_buckets(buckets, store->bucketCap, store->metas, store->count);
    } else {
        store->buckets[bucket] = (hash & ~(store->bucketCap - 1u)) | (atom + 1u);
    }
    return atom;
}

/* ---- The store ---- */

ChAtomStore *ch_atom_store_new(uint32_t buckets) {
    static const char reserved[] = "\xEE\x80\x82@@reserved_atom_0";
    ChAtomStore *store = (ChAtomStore *)calloc(1u, sizeof(ChAtomStore));
    if (store == NULL) abort();
    ch_atom_reserve_bytes(store, 1u);
    ch_atom_reserve_metas(store, 1u);
    store->bucketCap = buckets < 64u ? 64u : buckets;
    store->buckets = ch_atom_new_buckets(store->bucketCap);
    memset(store->buckets, 0, (size_t)store->bucketCap * sizeof(uint32_t));
    ch_atom_intern(store, (const uint8_t *)reserved, sizeof(reserved) - 1u);
    return store;
}

void ch_atom_store_free(ChAtomStore *store) {
    ch_atom_release(store->bytes, store->bytesMapped);
    ch_atom_release(store->metas, store->metasMapped);
    free(store->buckets);
    free(store);
}

void ch_atom_store_set(ChAtomStore *store, const uint8_t *bytes, size_t byteCount, const ChAtomMeta *metas, uint32_t count,
                       const uint32_t *buckets, uint32_t bucketCap) {
    /* The old atoms do not have to move to a larger block. */
    store->byteCount = 0u;
    store->count = 0u;
    ch_atom_reserve_bytes(store, byteCount);
    ch_atom_reserve_metas(store, count);
    if (byteCount > 0u) memcpy(store->bytes, bytes, byteCount);
    if (count > 0u) memcpy(store->metas, metas, (size_t)count * sizeof(ChAtomMeta));
    store->byteCount = byteCount;
    store->count = count;
    if (bucketCap != store->bucketCap) {
        free(store->buckets);
        store->buckets = ch_atom_new_buckets(bucketCap);
        store->bucketCap = bucketCap;
    }
    memcpy(store->buckets, buckets, (size_t)bucketCap * sizeof(uint32_t));
}
