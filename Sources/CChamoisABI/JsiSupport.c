/*
 * Native C11 JSI support routines and generational WeakObject table.
 * See include/JsiSupport.h.
 */

#include "include/JsiSupport.h"
#include "include/AtomStore.h"
#include "include/BigInt.h"
#include "include/ShapeStore.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- Generational WeakObject Table ---- */

typedef struct {
    uint32_t target;
    uint32_t generation;
    uint64_t tag;
    uint8_t occupied;
    uint8_t pad[7];
} ChWeakObjectSlot;

struct ChWeakObjectTable {
    ChWeakObjectSlot *slots;
    uint32_t count;
    uint32_t cap;
    uint32_t *freeList;
    uint32_t freeCount;
    uint32_t freeCap;
    uint32_t activeCount;
};

static struct ChWeakObjectTable *ch_weak_ensure_table(ChVmState *vm) {
    if (vm->weakObjectTable != NULL) return vm->weakObjectTable;
    struct ChWeakObjectTable *tbl = (struct ChWeakObjectTable *)calloc(1u, sizeof(struct ChWeakObjectTable));
    vm->weakObjectTable = tbl;
    return tbl;
}

uint64_t ch_weak_obj_alloc(ChVmState *vm, uint64_t objRaw) {
    if (vm == NULL) return 0u;
    struct ChWeakObjectTable *tbl = ch_weak_ensure_table(vm);
    if (tbl == NULL) return 0u;

    uint32_t target = 0u;
    uint64_t tag = CH_PTAG_OBJECT;
    if (ch_is_object(objRaw)) {
        target = ch_as_ptr(objRaw);
        tag = CH_PTAG_OBJECT;
    } else if (ch_is_closure(objRaw)) {
        target = ch_as_ptr(objRaw);
        tag = CH_PTAG_CLOSURE;
    }

    if (tbl->freeCount > 0u) {
        const uint32_t idx = tbl->freeList[--tbl->freeCount];
        ChWeakObjectSlot *e = &tbl->slots[idx];
        e->target = target;
        e->tag = tag;
        e->occupied = 1u;
        tbl->activeCount++;
        return ((uint64_t)e->generation << 32) | (uint64_t)idx;
    }

    if (tbl->count >= tbl->cap) {
        const uint32_t newCap = tbl->cap == 0u ? 16u : tbl->cap * 2u;
        ChWeakObjectSlot *next = (ChWeakObjectSlot *)realloc(tbl->slots, (size_t)newCap * sizeof(ChWeakObjectSlot));
        if (next == NULL) return 0u;
        tbl->slots = next;
        tbl->cap = newCap;
    }
    const uint32_t idx = tbl->count++;
    ChWeakObjectSlot *e = &tbl->slots[idx];
    e->target = target;
    e->generation = 1u;
    e->tag = tag;
    e->occupied = 1u;
    tbl->activeCount++;
    return ((uint64_t)1u << 32) | (uint64_t)idx;
}

uint64_t ch_weak_obj_lock(const ChVmState *vm, uint64_t packedHandle) {
    if (vm == NULL || vm->weakObjectTable == NULL) return CH_ETAG_UNDEFINED;
    const struct ChWeakObjectTable *tbl = vm->weakObjectTable;
    const uint32_t idx = (uint32_t)packedHandle;
    const uint32_t gen = (uint32_t)(packedHandle >> 32);
    if (idx >= tbl->count) return CH_ETAG_UNDEFINED;
    const ChWeakObjectSlot *e = &tbl->slots[idx];
    if (!e->occupied || e->generation != gen || e->target == 0u) return CH_ETAG_UNDEFINED;
    return e->tag | (uint64_t)e->target;
}

void ch_weak_obj_release(ChVmState *vm, uint64_t packedHandle) {
    if (vm == NULL || vm->weakObjectTable == NULL) return;
    struct ChWeakObjectTable *tbl = vm->weakObjectTable;
    const uint32_t idx = (uint32_t)packedHandle;
    const uint32_t gen = (uint32_t)(packedHandle >> 32);
    if (idx >= tbl->count) return;
    ChWeakObjectSlot *e = &tbl->slots[idx];
    if (!e->occupied || e->generation != gen) return;
    e->occupied = 0u;
    e->target = 0u;
    uint32_t nextGen = e->generation + 1u;
    if (nextGen == 0u) nextGen = 1u;
    e->generation = nextGen;
    if (tbl->activeCount > 0u) tbl->activeCount--;
    if (tbl->freeCount >= tbl->freeCap) {
        const uint32_t newCap = tbl->freeCap == 0u ? 16u : tbl->freeCap * 2u;
        uint32_t *next = (uint32_t *)realloc(tbl->freeList, (size_t)newCap * sizeof(uint32_t));
        if (next == NULL) return;
        tbl->freeList = next;
        tbl->freeCap = newCap;
    }
    tbl->freeList[tbl->freeCount++] = idx;
}

uint32_t ch_weak_obj_active_count(const ChVmState *vm) {
    if (vm == NULL || vm->weakObjectTable == NULL) return 0u;
    return vm->weakObjectTable->activeCount;
}

void ch_weak_obj_sweep(ChVmState *vm, const ChGcResolveInfo *info) {
    if (vm == NULL || vm->weakObjectTable == NULL || info == NULL) return;
    struct ChWeakObjectTable *tbl = vm->weakObjectTable;
    if (tbl->activeCount == 0u) return;
    const uint32_t n = tbl->count;
    ChWeakObjectSlot *slots = tbl->slots;
    for (uint32_t i = 0u; i < n; i++) {
        if (slots[i].occupied && slots[i].target != 0u) {
            slots[i].target = ch_gc_resolve_alive(info, slots[i].target);
        }
    }
}

void ch_weak_obj_free(ChVmState *vm) {
    if (vm == NULL || vm->weakObjectTable == NULL) return;
    struct ChWeakObjectTable *tbl = vm->weakObjectTable;
    free(tbl->slots);
    free(tbl->freeList);
    free(tbl);
    vm->weakObjectTable = NULL;
}

/* ---- JSI Cell, HostObject, HostFunction, and NativeState Inspection ---- */

int32_t ch_jsi_is_array(const ChVmState *vm, uint64_t val) {
    const uint8_t *cage = vm->cageBase;
    uint64_t cur = val;
    for (int steps = 0; steps < 32; steps++) {
        if (!ch_is_object(cur)) return 0;
        const uint32_t off = ch_as_ptr(cur);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY) return 1;
        if (hdr.kind == CH_CELL_PROXY) {
            ChProxyCell px;
            memcpy(&px, cage + off, sizeof(px));
            if (px.target == 0u) return 0;
            cur = CH_PTAG_OBJECT | (uint64_t)px.target;
            continue;
        }
        return 0;
    }
    return 0;
}

int32_t ch_jsi_is_function(const ChVmState *vm, uint64_t val) {
    if (ch_is_closure(val)) return 1;
    const uint8_t *cage = vm->cageBase;
    uint64_t cur = val;
    for (int steps = 0; steps < 32; steps++) {
        if (!ch_is_object(cur)) return 0;
        const uint32_t off = ch_as_ptr(cur);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_NATIVE_FN) return 1;
        if (hdr.kind == CH_CELL_PROXY) {
            ChProxyCell px;
            memcpy(&px, cage + off, sizeof(px));
            if (px.target == 0u) return 0;
            if ((hdr.aux & 1u) != 0u) return 1;
            cur = CH_PTAG_OBJECT | (uint64_t)px.target;
            continue;
        }
        return 0;
    }
    return 0;
}

int32_t ch_jsi_is_host_object(const ChVmState *vm, uint64_t val) {
    if (!ch_is_object(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_JSI_HOST_OBJ ? 1 : 0;
}

uint32_t ch_jsi_host_object_id(const ChVmState *vm, uint64_t val) {
    if (!ch_is_object(val)) return 0u;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0u;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    return hdr.kind == CH_CELL_JSI_HOST_OBJ ? hdr.extra : 0u;
}

int32_t ch_jsi_is_host_function(const ChVmState *vm, uint64_t val) {
    if (!ch_is_object(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    return (hdr.kind == CH_CELL_NATIVE_FN &&
            (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0u &&
            hdr.aux == CH_JSI_FN_AUX_HOST_FN) ? 1 : 0;
}

uint32_t ch_jsi_host_function_id(const ChVmState *vm, uint64_t val) {
    if (!ch_is_object(val)) return 0u;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0u;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_NATIVE_FN &&
        (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0u &&
        hdr.aux == CH_JSI_FN_AUX_HOST_FN) {
        return hdr.extra;
    }
    return 0u;
}

static uint32_t ch_jsi_ns_container(const uint8_t *cage, uint64_t val) {
    if (ch_is_closure(val)) {
        const uint32_t off = ch_as_ptr(val);
        if (off == 0u) return 0u;
        ChClosureCell cl;
        memcpy(&cl, cage + off, sizeof(cl));
        return cl.pad;
    }
    if (!ch_is_object(val)) return 0u;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0u;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    switch (hdr.kind) {
    case CH_CELL_OBJECT:
        return off;
    case CH_CELL_NATIVE_FN: {
        ChNativeFnCell nf;
        memcpy(&nf, cage + off, sizeof(nf));
        return nf.hostId;
    }
    case CH_CELL_HOST_OBJECT: {
        ChHostObjectCell ho;
        memcpy(&ho, cage + off, sizeof(ho));
        return ho.expando;
    }
    default:
        return 0u;
    }
}

int32_t ch_jsi_has_native_state(const ChVmState *vm, uint64_t val) {
    const uint8_t *cage = vm->cageBase;
    const uint32_t cOff = ch_jsi_ns_container(cage, val);
    if (cOff == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + cOff, sizeof(hdr));
    return (hdr.flags & CH_FLAG_NATIVE_STATE) != 0u ? 1 : 0;
}

uint32_t ch_jsi_get_native_state_id(const ChVmState *vm, uint64_t val, uint32_t nsAtomId) {
    const uint8_t *cage = vm->cageBase;
    const uint32_t cOff = ch_jsi_ns_container(cage, val);
    if (cOff == 0u) return 0u;
    ChObjectCell oc;
    memcpy(&oc, cage + cOff, sizeof(oc));
    if ((oc.header.flags & CH_FLAG_NATIVE_STATE) == 0u) return 0u;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (!ch_shape_find_any(vm->shapeStore, oc.header.extra, nsAtomId, &slot, &attrs)) return 0u;
    uint32_t sv = 0u;
    if (slot < oc.header.aux) {
        memcpy(&sv, cage + cOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4u);
    } else {
        if (oc.overflow == 0u) return 0u;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + oc.overflow, sizeof(ovf));
        const uint32_t ovIdx = slot - oc.header.aux;
        if (ovIdx >= ovf.len) return 0u;
        memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)ovIdx * 4u, 4u);
    }
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT) return 0u;
    const uint32_t nsOff = sv & ~CH_STAG_MASK;
    if (nsOff == 0u) return 0u;
    ChCellHeader nsHdr;
    memcpy(&nsHdr, cage + nsOff, sizeof(nsHdr));
    if (nsHdr.kind != CH_CELL_NATIVE_STATE) return 0u;
    return nsHdr.extra;
}

/* ---- JSI Shape & Enumerable Key Helpers ---- */

int32_t ch_jsi_lookup_shape_slot(
    const ChVmState *vm,
    uint32_t shapeId,
    uint32_t atomId,
    uint8_t *outFlags
) {
    const ChShapeStore *store = vm->shapeStore;
    const ChShapeDesc *s = ch_shape_desc(store, shapeId);
    if (s != NULL) {
        const uint8_t lazyBit = (s->special & CH_SHAPE_HAS_LAZY_PROPS) != 0u ? 2u : 0u;
        const ChPropEntry *e = ch_shape_find(store, s, atomId);
        if (e == NULL) {
            if (outFlags != NULL) *outFlags = lazyBit;
            return -1;
        }
        if (outFlags != NULL) *outFlags = ((e->attrs & CH_PROP_WRITABLE) != 0u ? 1u : 0u) | lazyBit;
        return (int32_t)e->slot;
    }
    const ChDictShape *d = ch_shape_dict(store, shapeId);
    if (d == NULL) {
        if (outFlags != NULL) *outFlags = 0u;
        return -1;
    }
    const uint8_t lazyBit = (d->special & CH_SHAPE_HAS_LAZY_PROPS) != 0u ? 2u : 0u;
    const ChDictEntry *de = ch_dict_find(d, atomId);
    if (de == NULL) {
        if (outFlags != NULL) *outFlags = lazyBit;
        return -1;
    }
    if (outFlags != NULL) *outFlags = ((de->attrs & CH_PROP_WRITABLE) != 0u ? 1u : 0u) | lazyBit;
    return (int32_t)de->slot;
}

static uint32_t ch_jsi_parse_array_index(const uint8_t *name, uint32_t len) {
    if (len == 0u || len > 10u || name[0] < '0' || name[0] > '9' || (name[0] == '0' && len > 1u)) {
        return UINT32_MAX;
    }
    uint64_t val = 0u;
    for (uint32_t i = 0u; i < len; i++) {
        if (name[i] < '0' || name[i] > '9') return UINT32_MAX;
        val = val * 10u + (uint64_t)(name[i] - '0');
    }
    return val < (uint64_t)UINT32_MAX ? (uint32_t)val : UINT32_MAX;
}

static int ch_jsi_is_hidden_atom(const ChAtomStore *atoms, uint32_t atomId) {
    if (atomId == 0u || atomId >= atoms->count) return 1;
    const ChAtomMeta *m = &atoms->metas[atomId];
    const uint32_t len = CH_ATOM_LEN(m);
    if (len < 3u) return 0;
    const uint8_t *p = atoms->bytes + m->off;
    if (p[0] != 0xEEu || p[1] != 0x80u) return 0;
    /* U+E002 internalPrefix, U+E001 privPrefix, or U+E000@@ symPrefix */
    if (p[2] == 0x82u || p[2] == 0x81u) return 1;
    if (p[2] == 0x80u && len >= 5u && p[3] == '@' && p[4] == '@') return 1;
    return 0;
}

typedef struct {
    uint32_t index;
    uint32_t atom;
} ChJsiIdxAtom;

static int ch_jsi_cmp_idx_atom(const void *a, const void *b) {
    const uint32_t ia = ((const ChJsiIdxAtom *)a)->index;
    const uint32_t ib = ((const ChJsiIdxAtom *)b)->index;
    return (ia > ib) - (ia < ib);
}

static int ch_jsi_shape_has_any_enumerable(const ChShapeStore *store, uint32_t shapeId) {
    const ChShapeDesc *s = ch_shape_desc(store, shapeId);
    if (s != NULL) {
        const ChPropEntry *e = ch_prop_entries(store, s->table);
        for (uint32_t i = 0u; i < s->tableCount; i++) {
            if ((e[i].attrs & CH_PROP_ENUMERABLE) != 0u) return 1;
        }
        return 0;
    }
    const ChDictShape *d = ch_shape_dict(store, shapeId);
    if (d != NULL) {
        for (uint32_t i = 0u; i < d->entryCount; i++) {
            if (d->entries[i].atom != CH_DICT_DEAD_ATOM &&
                (d->entries[i].attrs & CH_PROP_ENUMERABLE) != 0u) {
                return 1;
            }
        }
    }
    return 0;
}

int32_t ch_jsi_read_shape_enum_keys(
    const ChVmState *vm,
    uint32_t shapeId,
    uint32_t *stackBuf,
    size_t stackCap,
    uint32_t **heapBuf,
    size_t *outCount
) {
    *heapBuf = NULL;
    *outCount = 0u;
    const ChShapeStore *store = vm->shapeStore;
    const ChAtomStore *atoms = vm->atomStore;

    const ChShapeDesc *s = ch_shape_desc(store, shapeId);
    const ChDictShape *d = (s == NULL) ? ch_shape_dict(store, shapeId) : NULL;
    if (s == NULL && d == NULL) return 1;

    const uint8_t special = (s != NULL) ? s->special : d->special;
    if ((special & CH_SHAPE_HAS_LAZY_PROPS) != 0u) return 0;

    const uint32_t rawCount = (s != NULL) ? s->tableCount : d->entryCount;
    if (rawCount == 0u) return 1;

    /* First pass: count matching index keys and string keys. */
    size_t idxCount = 0u;
    size_t strCount = 0u;
    const ChPropEntry *sharedEntries = (s != NULL) ? ch_prop_entries(store, s->table) : NULL;

    for (uint32_t i = 0u; i < rawCount; i++) {
        uint32_t atom = 0u;
        uint8_t attrs = 0u;
        if (s != NULL) {
            atom = sharedEntries[i].atom;
            attrs = sharedEntries[i].attrs;
        } else {
            atom = d->entries[i].atom;
            if (atom == CH_DICT_DEAD_ATOM) continue;
            attrs = d->entries[i].attrs;
        }
        if ((attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        if (ch_jsi_is_hidden_atom(atoms, atom)) continue;
        const ChAtomMeta *m = &atoms->metas[atom];
        const uint32_t len = CH_ATOM_LEN(m);
        const uint8_t *bytes = atoms->bytes + m->off;
        if (len > 0u && bytes[0] >= '0' && bytes[0] <= '9' &&
            ch_jsi_parse_array_index(bytes, len) != UINT32_MAX) {
            idxCount++;
        } else {
            strCount++;
        }
    }

    const size_t total = idxCount + strCount;
    if (total == 0u) return 1;

    uint32_t *out = stackBuf;
    if (total > stackCap || out == NULL) {
        out = (uint32_t *)malloc(total * sizeof(uint32_t));
        if (out == NULL) return -1;
        *heapBuf = out;
    }

    ChJsiIdxAtom idxStack[64];
    ChJsiIdxAtom *idxArr = idxStack;
    ChJsiIdxAtom *idxHeap = NULL;
    if (idxCount > 64u) {
        idxHeap = (ChJsiIdxAtom *)malloc(idxCount * sizeof(ChJsiIdxAtom));
        if (idxHeap == NULL) {
            if (*heapBuf != NULL) {
                free(*heapBuf);
                *heapBuf = NULL;
            }
            return -1;
        }
        idxArr = idxHeap;
    }

    size_t idxPos = 0u;
    size_t strPos = idxCount;
    for (uint32_t i = 0u; i < rawCount; i++) {
        uint32_t atom = 0u;
        uint8_t attrs = 0u;
        if (s != NULL) {
            atom = sharedEntries[i].atom;
            attrs = sharedEntries[i].attrs;
        } else {
            atom = d->entries[i].atom;
            if (atom == CH_DICT_DEAD_ATOM) continue;
            attrs = d->entries[i].attrs;
        }
        if ((attrs & CH_PROP_ENUMERABLE) == 0u) continue;
        if (ch_jsi_is_hidden_atom(atoms, atom)) continue;
        const ChAtomMeta *m = &atoms->metas[atom];
        const uint32_t len = CH_ATOM_LEN(m);
        const uint8_t *bytes = atoms->bytes + m->off;
        if (len > 0u && bytes[0] >= '0' && bytes[0] <= '9') {
            const uint32_t u = ch_jsi_parse_array_index(bytes, len);
            if (u != UINT32_MAX) {
                idxArr[idxPos].index = u;
                idxArr[idxPos].atom = atom;
                idxPos++;
                continue;
            }
        }
        out[strPos++] = atom;
    }

    if (idxCount > 1u) {
        if (idxCount <= 16u) {
            for (size_t i = 1u; i < idxCount; i++) {
                ChJsiIdxAtom key = idxArr[i];
                size_t j = i;
                while (j > 0u && idxArr[j - 1u].index > key.index) {
                    idxArr[j] = idxArr[j - 1u];
                    j--;
                }
                idxArr[j] = key;
            }
        } else {
            qsort(idxArr, idxCount, sizeof(ChJsiIdxAtom), ch_jsi_cmp_idx_atom);
        }
    }
    for (size_t i = 0u; i < idxCount; i++) {
        out[i] = idxArr[i].atom;
    }
    free(idxHeap);
    *outCount = total;
    return 1;
}

int32_t ch_jsi_get_property_names_fast(ChVmState *vm, uint64_t objRaw, uint64_t *outArrRaw) {
    if (vm->gcStress != 0u || vm->arrayProto == 0u || !ch_is_object(objRaw)) return 0;
    const uint32_t objOff = ch_as_ptr(objRaw);
    if (objOff == 0u) return 0;

    uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + objOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT) return 0;

    /* Verify simple prototype: null or Object.prototype with no enumerable properties. */
    if (oc.proto != 0u) {
        if (oc.proto != vm->objectProto) return 0;
        ChCellHeader pHdr;
        memcpy(&pHdr, cage + oc.proto, sizeof(pHdr));
        if (pHdr.kind != CH_CELL_OBJECT) return 0;
        if (ch_jsi_shape_has_any_enumerable(vm->shapeStore, pHdr.extra)) return 0;
    }

    uint32_t stackAtoms[64];
    uint32_t *heapAtoms = NULL;
    size_t count = 0u;
    const int32_t kr = ch_jsi_read_shape_enum_keys(
        vm, oc.header.extra, stackAtoms, 64u, &heapAtoms, &count
    );
    if (kr <= 0) return 0;
    const uint32_t *keyAtoms = (heapAtoms != NULL) ? heapAtoms : stackAtoms;

    if (count > 65536u) {
        free(heapAtoms);
        return 0;
    }
    const uint32_t n = (uint32_t)count;
    const uint32_t cap = n < 4u ? 4u : n;
    const uint32_t stSize = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSize = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);

    const ChAtomStore *atoms = vm->atomStore;
    uint64_t totalBytes = (uint64_t)stSize + (uint64_t)arrSize;
    for (uint32_t i = 0u; i < n; i++) {
        const ChAtomMeta *m = &atoms->metas[keyAtoms[i]];
        const uint32_t len = CH_ATOM_LEN(m);
        if (len > 4096u) {
            free(heapAtoms);
            return 0;
        }
        totalBytes += (uint64_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
    }

    const uint32_t start = vm->nurseryPtr;
    if (totalBytes > (uint64_t)(vm->nurseryEnd - start)) {
        free(heapAtoms);
        return 0;
    }

    vm->nurseryPtr = start + (uint32_t)totalBytes;
    const uint8_t allocFlags = vm->allocFlags;

    const uint32_t stOff = start;
    const uint32_t arrOff = stOff + stSize;
    uint32_t strCur = arrOff + arrSize;

    const ChSmallValueArrayCell stCell = {
        { CH_CELL_SV_ARRAY, allocFlags, 0u, cap },
        n,
        0u
    };
    memcpy(cage + stOff, &stCell, sizeof(stCell));
    uint8_t *slotBase = cage + stOff + sizeof(ChSmallValueArrayCell);

    for (uint32_t i = 0u; i < n; i++) {
        const uint32_t atom = keyAtoms[i];
        const ChAtomMeta *m = &atoms->metas[atom];
        const uint32_t len = CH_ATOM_LEN(m);
        const int isAscii = CH_ATOM_IS_ASCII(m) ? 1 : 0;
        const uint32_t cellBytes = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
        const ChStringInlineCell sc = {
            { CH_CELL_STRING_INLINE, (uint8_t)(allocFlags | (isAscii ? CH_FLAG_ASCII : 0u)), 0u, len },
            m->hash,
            (isAscii && len > 0u) ? atom : 0u
        };
        memcpy(cage + strCur, &sc, sizeof(sc));
        if (len > 0u) {
            memcpy(cage + strCur + sizeof(sc), atoms->bytes + m->off, len);
        }
        const uint32_t sv = strCur | CH_STAG_STRING;
        memcpy(slotBase + (size_t)i * 4u, &sv, 4u);
        ch_check_write_barrier(vm, stOff, sv);
        strCur += cellBytes;
    }
    for (uint32_t i = n; i < cap; i++) {
        const uint32_t empty = CH_SV_EMPTY;
        memcpy(slotBase + (size_t)i * 4u, &empty, 4u);
    }

    const ChArrayCell ac = {
        { CH_CELL_ARRAY, allocFlags, CH_ELEM_PACKED_SV, n },
        stOff,
        vm->arrayProto
    };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    ch_check_write_barrier(vm, arrOff, stOff | CH_STAG_OBJECT);

    free(heapAtoms);
    *outArrRaw = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* ---- JSI Array & TypedArray Fast Paths ---- */

int32_t ch_jsi_alloc_array_fast(ChVmState *vm, uint32_t len, uint64_t *outArrRaw) {
    if (vm->gcStress != 0u || vm->arrayProto == 0u || len > 4096u) return 0;
    const uint32_t cap = len == 0u ? 4u : len;
    const uint32_t stSize = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSize = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t total = stSize + arrSize;
    const uint32_t start = vm->nurseryPtr;
    if (total > vm->nurseryEnd - start) return 0;

    vm->nurseryPtr = start + total;
    uint8_t *cage = vm->cageBase;
    const uint8_t allocFlags = vm->allocFlags;

    const uint32_t stOff = start;
    const uint32_t arrOff = start + stSize;
    const ChSmallValueArrayCell stCell = {
        { CH_CELL_SV_ARRAY, allocFlags, 0u, cap },
        len,
        0u
    };
    memcpy(cage + stOff, &stCell, sizeof(stCell));
    uint8_t *slotBase = cage + stOff + sizeof(ChSmallValueArrayCell);
    for (uint32_t i = 0u; i < len; i++) {
        const uint32_t u = CH_SV_UNDEFINED;
        memcpy(slotBase + (size_t)i * 4u, &u, 4u);
    }
    for (uint32_t i = len; i < cap; i++) {
        const uint32_t e = CH_SV_EMPTY;
        memcpy(slotBase + (size_t)i * 4u, &e, 4u);
    }
    const ChArrayCell ac = {
        { CH_CELL_ARRAY, allocFlags, CH_ELEM_PACKED_SV, len },
        stOff,
        vm->arrayProto
    };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    ch_check_write_barrier(vm, arrOff, stOff | CH_STAG_OBJECT);
    *outArrRaw = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

int32_t ch_jsi_array_size_fast(const ChVmState *vm, uint64_t arrRaw, size_t *outLen) {
    if (!ch_is_object(arrRaw)) return 0;
    const uint32_t off = ch_as_ptr(arrRaw);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, vm->cageBase + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_ARRAY) return 0;
    *outLen = (size_t)hdr.extra;
    return 1;
}

int32_t ch_jsi_array_push_many_fast(
    ChVmState *vm,
    uint64_t arrRaw,
    const uint64_t *elems,
    size_t count,
    size_t *outNewLen
) {
    if (vm->gcStress != 0u || !ch_is_object(arrRaw)) return 0;
    const uint32_t arrOff = ch_as_ptr(arrRaw);
    if (arrOff == 0u) return 0;

    uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + arrOff, sizeof(ac));
    if (ac.header.kind != CH_CELL_ARRAY ||
        (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) != 0u ||
        ac.header.aux != CH_ELEM_PACKED_SV ||
        ac.storage == 0u) {
        return 0;
    }

    const uint32_t curLen = ac.header.extra;
    if (count > (size_t)CH_ARRAY_DENSE_LIMIT || (size_t)curLen + count > (size_t)CH_ARRAY_DENSE_LIMIT) {
        return 0;
    }
    const uint32_t newLen = curLen + (uint32_t)count;

    ChSmallValueArrayCell sa;
    memcpy(&sa, cage + ac.storage, sizeof(sa));
    if (sa.len != curLen) return 0;
    if (count == 0u) {
        *outNewLen = (size_t)curLen;
        return 1;
    }

    uint32_t stOff = ac.storage;
    uint32_t growBytes = 0u;
    uint32_t newCap = sa.header.extra;
    if (newLen > sa.header.extra) {
        const uint64_t doubled = (uint64_t)sa.header.extra * 2u;
        newCap = (doubled > (uint64_t)newLen) ? (uint32_t)doubled : newLen;
        if (newCap < 4u) newCap = 4u;
        growBytes = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)newCap * 4u + 7u) & ~(size_t)7u);
    }

    /* Count boxed doubles needed before mutating nursery or storage. */
    uint64_t boxBytes = 0u;
    for (size_t i = 0u; i < count; i++) {
        uint32_t tmpSv = 0u;
        if (!ch_try_pack_sv_noalloc(elems[i], &tmpSv)) {
            boxBytes += 16u;
        }
    }
    const uint64_t needed = (uint64_t)growBytes + boxBytes;
    if (needed > (uint64_t)(vm->nurseryEnd - vm->nurseryPtr)) return 0;

    const uint8_t allocFlags = vm->allocFlags;
    if (growBytes > 0u) {
        const uint32_t newStOff = vm->nurseryPtr;
        vm->nurseryPtr = newStOff + growBytes;
        const ChSmallValueArrayCell newSa = {
            { CH_CELL_SV_ARRAY, allocFlags, 0u, newCap },
            curLen,
            sa.pad
        };
        memcpy(cage + newStOff, &newSa, sizeof(newSa));
        if (curLen > 0u) {
            memcpy(
                cage + newStOff + sizeof(ChSmallValueArrayCell),
                cage + stOff + sizeof(ChSmallValueArrayCell),
                (size_t)curLen * 4u
            );
        }
        if (sa.pad != 0u) {
            ch_check_write_barrier(vm, newStOff, sa.pad | CH_STAG_OBJECT);
        }
        memcpy(cage + arrOff + offsetof(ChArrayCell, storage), &newStOff, 4u);
        ch_check_write_barrier(vm, arrOff, newStOff | CH_STAG_OBJECT);
        stOff = newStOff;
    }

    uint8_t *slotBase = cage + stOff + sizeof(ChSmallValueArrayCell);
    for (size_t i = 0u; i < count; i++) {
        uint32_t sv = 0u;
        if (!ch_try_pack_sv_fast(vm, elems[i], &sv)) {
            /* Unreachable because we pre-checked exact nursery room above. */
            return 0;
        }
        memcpy(slotBase + (size_t)(curLen + (uint32_t)i) * 4u, &sv, 4u);
        ch_check_write_barrier(vm, stOff, sv);
    }
    memcpy(cage + stOff + offsetof(ChSmallValueArrayCell, len), &newLen, 4u);
    memcpy(cage + arrOff + offsetof(ChCellHeader, extra), &newLen, 4u);
    *outNewLen = (size_t)newLen;
    return 1;
}

int32_t ch_jsi_alloc_uint8array_from_buffer_fast(
    ChVmState *vm,
    uint64_t abRaw,
    uint32_t byteOffset,
    uint32_t length,
    uint64_t *outTaRaw
) {
    if (!ch_is_object(abRaw)) return -1;
    const uint32_t abOff = ch_as_ptr(abRaw);
    if (abOff == 0u) return -1;
    uint8_t *cage = vm->cageBase;
    ChArrayBufferCell ab;
    memcpy(&ab, cage + abOff, sizeof(ab));
    if (ab.header.kind != CH_CELL_ARRAY_BUFFER) return -1;
    const uint32_t abLen = (ab.header.flags & CH_FLAG_DETACHED) != 0u ? 0u : ab.header.extra;
    if ((uint64_t)byteOffset + (uint64_t)length > (uint64_t)abLen) return -2;

    if (vm->gcStress != 0u) return 0;
    const uint32_t taSize = (uint32_t)((sizeof(ChTypedArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t taOff = vm->nurseryPtr;
    if (taSize > vm->nurseryEnd - taOff) return 0;
    vm->nurseryPtr = taOff + taSize;

    const ChTypedArrayCell ta = {
        { CH_CELL_TYPED_ARRAY, vm->allocFlags, (uint16_t)CH_TA_UINT8, length },
        abOff,
        byteOffset
    };
    memcpy(cage + taOff, &ta, sizeof(ta));
    ch_check_write_barrier(vm, taOff, abOff | CH_STAG_OBJECT);
    *outTaRaw = CH_PTAG_OBJECT | (uint64_t)taOff;
    return 1;
}

/* ---- JSI Atom & Exception Summary Helpers ---- */

static int ch_jsi_has_wtf8_surrogate(const uint8_t *bytes, size_t len) {
    const uint8_t *p = bytes;
    const uint8_t *const end = bytes + len;
    while (p < end && (p = (const uint8_t *)memchr(p, 0xED, (size_t)(end - p))) != NULL) {
        if (p + 2 < end && p[1] >= 0xA0u && p[1] <= 0xBFu && (p[2] & 0xC0u) == 0x80u) {
            return 1;
        }
        p++;
    }
    return 0;
}

uint32_t ch_jsi_intern_atom_from_string(ChVmState *vm, uint64_t strRaw) {
    if (!ch_is_string(strRaw)) return 0u;
    const uint32_t off = ch_as_ptr(strRaw);
    if (off == 0u) return 0u;
    const uint8_t *cage = vm->cageBase;
    ChStringInlineCell cell;
    memcpy(&cell, cage + off, sizeof(cell));
    const uint32_t len = cell.header.extra;
    const int isAscii = (cell.header.flags & CH_FLAG_ASCII) != 0u;
    const uint8_t *bytes = NULL;

    if (cell.header.kind == CH_CELL_STRING_INLINE) {
        if (isAscii && len > 0u && cell.pad != 0u) return cell.pad;
        bytes = cage + off + sizeof(ChStringInlineCell);
    } else if (cell.header.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        bytes = ext.ptr;
    } else {
        return 0u;
    }

    if (len == 0u || bytes == NULL) {
        return ch_atom_intern(vm->atomStore, (const uint8_t *)"", 0u);
    }
    if (isAscii || !ch_jsi_has_wtf8_surrogate(bytes, len)) {
        const uint32_t atom = ch_atom_intern(vm->atomStore, bytes, len);
        if (cell.header.kind == CH_CELL_STRING_INLINE && isAscii && atom != 0u) {
            memcpy(vm->cageBase + off + offsetof(ChStringInlineCell, pad), &atom, 4u);
        }
        return atom;
    }
    /* WTF-8 lone surrogates expand via UTF-8 maximal-subpart replacement in Swift readString(). */
    return 0u;
}

uint32_t ch_jsi_intern_atom_utf16(ChVmState *vm, const uint16_t *units, size_t len) {
    if (len == 0u || units == NULL) {
        return ch_atom_intern(vm->atomStore, (const uint8_t *)"", 0u);
    }
    const size_t maxBytes = len * 3u;
    uint8_t stackBuf[512];
    uint8_t *buf = stackBuf;
    uint8_t *heapBuf = NULL;
    if (maxBytes > sizeof(stackBuf)) {
        heapBuf = (uint8_t *)malloc(maxBytes);
        if (heapBuf == NULL) return 0u;
        buf = heapBuf;
    }
    size_t out = 0u;
    for (size_t i = 0u; i < len; i++) {
        const uint32_t u = units[i];
        if (u < 0x80u) {
            buf[out++] = (uint8_t)u;
        } else if (u < 0x800u) {
            buf[out++] = (uint8_t)(0xC0u | (u >> 6));
            buf[out++] = (uint8_t)(0x80u | (u & 0x3Fu));
        } else if (u >= 0xD800u && u <= 0xDBFFu && i + 1u < len &&
                   units[i + 1u] >= 0xDC00u && units[i + 1u] <= 0xDFFFu) {
            const uint32_t cp = 0x10000u + (((u - 0xD800u) << 10) | ((uint32_t)units[++i] - 0xDC00u));
            buf[out++] = (uint8_t)(0xF0u | (cp >> 18));
            buf[out++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
            buf[out++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
            buf[out++] = (uint8_t)(0x80u | (cp & 0x3Fu));
        } else if (u >= 0xD800u && u <= 0xDFFFu) {
            /* Lone surrogate -> U+FFFD */
            buf[out++] = 0xEFu;
            buf[out++] = 0xBFu;
            buf[out++] = 0xBDu;
        } else {
            buf[out++] = (uint8_t)(0xE0u | (u >> 12));
            buf[out++] = (uint8_t)(0x80u | ((u >> 6) & 0x3Fu));
            buf[out++] = (uint8_t)(0x80u | (u & 0x3Fu));
        }
    }
    const uint32_t atom = ch_atom_intern(vm->atomStore, buf, out);
    free(heapBuf);
    return atom;
}

int32_t ch_jsi_read_atom_utf8(
    const ChVmState *vm,
    uint32_t atomId,
    const uint8_t **outPtr,
    size_t *outLen
) {
    const ChAtomStore *atoms = vm->atomStore;
    if (atomId >= atoms->count) {
        *outPtr = (const uint8_t *)"";
        *outLen = 0u;
        return 1;
    }
    const ChAtomMeta *m = &atoms->metas[atomId];
    const uint32_t len = CH_ATOM_LEN(m);
    const uint8_t *bytes = atoms->bytes + m->off;
    /* Symbol atoms start with U+E000 + "@@" (0xEE 0x80 0x80 0x40 0x40). */
    if (len >= 5u && bytes[0] == 0xEEu && bytes[1] == 0x80u && bytes[2] == 0x80u &&
        bytes[3] == '@' && bytes[4] == '@') {
        return 0;
    }
    *outPtr = bytes;
    *outLen = (size_t)len;
    return 1;
}

static int ch_jsi_read_string_view(
    const uint8_t *cage,
    uint64_t val,
    const uint8_t **outPtr,
    uint32_t *outLen
) {
    if (!ch_is_string(val)) return 0;
    const uint32_t off = ch_as_ptr(val);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        *outPtr = cage + off + sizeof(ChStringInlineCell);
        *outLen = hdr.extra;
        return 1;
    }
    if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        if (ext.ptr == NULL && hdr.extra > 0u) return 0;
        *outPtr = ext.ptr;
        *outLen = hdr.extra;
        return 1;
    }
    return 0;
}

static int ch_jsi_read_own_slot(
    const ChVmState *vm,
    uint32_t objOff,
    uint32_t atomId,
    uint64_t *outVal
) {
    const uint8_t *cage = vm->cageBase;
    ChObjectCell oc;
    memcpy(&oc, cage + objOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT) return 0;
    uint32_t slot = 0u;
    uint8_t attrs = 0u;
    if (!ch_shape_find_any(vm->shapeStore, oc.header.extra, atomId, &slot, &attrs)) return 0;
    uint32_t sv = 0u;
    if (slot < oc.header.aux) {
        memcpy(&sv, cage + objOff + sizeof(ChObjectCell) + (size_t)slot * 4u, 4u);
    } else {
        if (oc.overflow == 0u) return 0;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + oc.overflow, sizeof(ovf));
        const uint32_t ovIdx = slot - oc.header.aux;
        if (ovIdx >= ovf.len) return 0;
        memcpy(&sv, cage + oc.overflow + sizeof(ChSmallValueArrayCell) + (size_t)ovIdx * 4u, 4u);
    }
    *outVal = ch_unpack_sv(cage, sv);
    return 1;
}

static int32_t ch_jsi_emit_lit(char *buf, size_t cap, size_t *outLen, const char *s, size_t n) {
    if (n > cap) return 0;
    if (n > 0u) memcpy(buf, s, n);
    *outLen = n;
    return 1;
}

int32_t ch_jsi_safe_exception_summary(
    const ChVmState *vm,
    uint64_t excRaw,
    uint32_t nameAtom,
    uint32_t msgAtom,
    char *buf,
    size_t cap,
    size_t *outLen
) {
    if (excRaw == CH_ETAG_UNDEFINED) return ch_jsi_emit_lit(buf, cap, outLen, "undefined", 9u);
    if (excRaw == CH_ETAG_NULL) return ch_jsi_emit_lit(buf, cap, outLen, "null", 4u);
    if (excRaw == CH_ETAG_TRUE) return ch_jsi_emit_lit(buf, cap, outLen, "true", 4u);
    if (excRaw == CH_ETAG_FALSE) return ch_jsi_emit_lit(buf, cap, outLen, "false", 5u);
    if (ch_is_number(excRaw)) {
        const double d = ch_u64_to_f64(excRaw);
        if (d >= -2147483648.0 && d <= 2147483647.0) {
            const int32_t v = (int32_t)d;
            if ((double)v == d) {
                char tmp[16];
                const int n = snprintf(tmp, sizeof(tmp), "%d", v);
                if (n < 0 || (size_t)n > cap) return 0;
                memcpy(buf, tmp, (size_t)n);
                *outLen = (size_t)n;
                return 1;
            }
        }
        return 0; /* non-int32 double -> Swift ecmaDoubleToString */
    }

    const uint8_t *cage = vm->cageBase;
    if (ch_is_string(excRaw)) {
        const uint8_t *p = NULL;
        uint32_t len = 0u;
        if (!ch_jsi_read_string_view(cage, excRaw, &p, &len)) return 0;
        if ((size_t)len > cap) return 0;
        if (len > 0u) memcpy(buf, p, len);
        *outLen = (size_t)len;
        return 1;
    }
    if (ch_is_cell(excRaw)) {
        const uint32_t off = ch_as_ptr(excRaw);
        if (off == 0u) return 0;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_BIGINT) {
            char *heapBuf = NULL;
            size_t biLen = 0u;
            const char *res = ch_bigint_to_string(cage, excRaw, 10, buf, cap, &heapBuf, &biLen);
            if (res == NULL) return 0;
            if (heapBuf != NULL) {
                free(heapBuf);
                return 0; /* exceeded stack cap */
            }
            *outLen = biLen;
            return 1;
        }
        return 0; /* Symbol -> Swift */
    }
    if (ch_is_closure(excRaw)) return ch_jsi_emit_lit(buf, cap, outLen, "[Function]", 10u);
    if (ch_is_object(excRaw)) {
        const uint32_t off = ch_as_ptr(excRaw);
        if (off == 0u) return ch_jsi_emit_lit(buf, cap, outLen, "[object Object]", 15u);
        ChObjectCell oc;
        memcpy(&oc, cage + off, sizeof(oc));
        if (oc.header.kind != CH_CELL_OBJECT) {
            return ch_jsi_emit_lit(buf, cap, outLen, "[object Object]", 15u);
        }
        const uint8_t *namePtr = NULL;
        uint32_t nameLen = 0u;
        int hasName = 0;
        uint64_t nameVal = CH_ETAG_UNDEFINED;
        if (ch_jsi_read_own_slot(vm, off, nameAtom, &nameVal)) {
            hasName = ch_jsi_read_string_view(cage, nameVal, &namePtr, &nameLen);
        }
        if (!hasName && oc.proto != 0u) {
            uint64_t protoNameVal = CH_ETAG_UNDEFINED;
            if (ch_jsi_read_own_slot(vm, oc.proto, nameAtom, &protoNameVal) &&
                ch_jsi_read_string_view(cage, protoNameVal, &namePtr, &nameLen) &&
                nameLen > 0u) {
                hasName = 1;
            } else {
                /* Prototype may have constructor closure name; let Swift resolve if absent. */
                return 0;
            }
        }
        const uint8_t *msgPtr = NULL;
        uint32_t msgLen = 0u;
        int hasMsg = 0;
        uint64_t msgVal = CH_ETAG_UNDEFINED;
        if (ch_jsi_read_own_slot(vm, off, msgAtom, &msgVal)) {
            hasMsg = ch_jsi_read_string_view(cage, msgVal, &msgPtr, &msgLen);
        }
        if (hasName && nameLen > 0u) {
            if (hasMsg && msgLen > 0u) {
                const size_t total = (size_t)nameLen + 2u + (size_t)msgLen;
                if (total > cap) return 0;
                memcpy(buf, namePtr, nameLen);
                buf[nameLen] = ':';
                buf[nameLen + 1u] = ' ';
                memcpy(buf + nameLen + 2u, msgPtr, msgLen);
                *outLen = total;
                return 1;
            }
            if ((size_t)nameLen > cap) return 0;
            memcpy(buf, namePtr, nameLen);
            *outLen = (size_t)nameLen;
            return 1;
        }
        if (hasMsg) {
            if ((size_t)msgLen > cap) return 0;
            if (msgLen > 0u) memcpy(buf, msgPtr, msgLen);
            *outLen = (size_t)msgLen;
            return 1;
        }
        return ch_jsi_emit_lit(buf, cap, outLen, "[object Object]", 15u);
    }
    *outLen = 0u;
    return 1;
}
