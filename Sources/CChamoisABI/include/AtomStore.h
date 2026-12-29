/*
 * The atoms of a VM: one number for each property name (ChAtomStore in DispatchABI.h). `AtomTable` in Swift uses
 * these functions, and C code can find and add atoms without a call into Swift.
 */
#ifndef CHAMOIS_ATOM_STORE_H
#define CHAMOIS_ATOM_STORE_H

#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

/* `buckets` is the first number of buckets, a power of two. Atom 0 is in use from the start: no property has it. */
ChAtomStore *ch_atom_store_new(uint32_t buckets);
void ch_atom_store_free(ChAtomStore *store);
/* Replaces all atoms. `bucketCap` is a power of two, and `buckets` comes from ch_atom_fill_buckets or a store. */
void ch_atom_store_set(ChAtomStore *store, const uint8_t *bytes, size_t byteCount, const ChAtomMeta *metas, uint32_t count,
                       const uint32_t *buckets, uint32_t bucketCap);

/* A hash of the bytes that reads 8 bytes at a time. */
uint32_t ch_atom_hash(const uint8_t *bytes, size_t len);
void ch_atom_fill_buckets(uint32_t *buckets, uint32_t cap, const ChAtomMeta *metas, uint32_t count);

/* The atom of a name in valid WTF-8. Adds it when it does not exist. `bytes` can not point into the store. */
uint32_t ch_atom_intern(ChAtomStore *store, const uint8_t *bytes, size_t len);
/* The atom of a name, or 0. */
uint32_t ch_atom_find(const ChAtomStore *store, const uint8_t *bytes, size_t len);

#define CH_ATOM_LEN(meta)      ((meta)->lenAndFlags & 0x7fffffffu)
#define CH_ATOM_IS_ASCII(meta) (((meta)->lenAndFlags & 0x80000000u) != 0u)

/* The first byte of the name, or 0 for the empty name. It tells the kind of the name:
 * 0xEE for a symbol (U+E000), a private name (U+E001), or an internal slot (U+E002), and a digit for an index. */
static inline uint8_t ch_atom_first_byte(const ChAtomStore *store, uint32_t atom) {
    const ChAtomMeta *m = &store->metas[atom];
    return CH_ATOM_LEN(m) == 0u ? 0u : store->bytes[m->off];
}

#ifdef __cplusplus
}
#endif

#endif
