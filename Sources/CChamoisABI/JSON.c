/*
 * Chamois Native C11 JSON.parse & JSON.stringify (JSON.c)
 *
 * Designed for direct zero-copy interoperability with Chamois's 32-bit cage:
 *   - ARM64 NEON / SWAR 16-byte string scanning & escaping
 *   - C-side open-addressed shape transition cache (zero key String allocations on parse)
 *   - C-side per-shape pre-quoted key cache (single memcpy per property on stringify)
 *   - 2-digit lookup table integer formatting (zero snprintf on SMI/int64)
 *   - 100% GC-safe via vm->cTempRoots tracing (verified under gcStress = true)
 *   - Strict-aliasing & UBSan clean (memcpy for all packed/cage accesses)
 */

#include "DispatchABI.h"
#include "ChamoisPlatform.h"
#include "NumberText.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#define CH_JSON_NEON 1
#else
#define CH_JSON_NEON 0
#endif

#define CH_JSON_MAX_DEPTH       512u
#define CH_JSON_LACKS_TOJSON_CAP 64u
#define CH_JSON_CLEAN_PROTOS    16u
#define CH_JSON_CLEAN_PROTO_INDEX(proto) (((proto) * 2654435761u) >> 28)
#define CH_JSON_TRANS_CAP       512u
#define CH_JSON_TRANS_MASK      (CH_JSON_TRANS_CAP - 1u)
#define CH_JSON_PRED_CAP        256u
#define CH_JSON_PRED_MASK       (CH_JSON_PRED_CAP - 1u)
#define CH_JSON_PRED_KEY_MAX    48u
#define CH_JSON_INLINE_KEY_MAX  40u

/* =========================================================================
 * C-side Shape Transition & Stringify Caches (owned by ChVmState.jsonCache)
 * ========================================================================= */

typedef struct {
    uint32_t parentShapeId;
    uint32_t nextShapeId;
    uint16_t slot;
    uint16_t rawLen;        /* length of "\"key\":" */
    uint8_t valid;
    uint8_t pad[3];
    uint64_t rawLo;
    uint64_t rawHi;
    uint64_t maskLo;
    uint64_t maskHi;
    uint8_t rawBytes[CH_JSON_PRED_KEY_MAX];
} ChJsonKeyPred;

typedef struct {
    uint32_t parentShapeId;
    uint32_t keyHash;
    uint32_t nextShapeId;
    uint16_t slot;
    uint16_t keyLen;
    uint8_t occupied;
    uint8_t heapKey;
    uint8_t pad[6];
    union {
        uint8_t inlineBytes[CH_JSON_INLINE_KEY_MAX];
        uint8_t *heapBytes;
    } key;
} ChJsonTransEntry;

typedef struct ChJsonShapeSlot ChJsonShapeSlot;

typedef struct {
    uint8_t *quotedKey;    /* "\"escaped_key\":" (no trailing space), and at least 15 bytes more */
    ChJsonShapeSlot *child; /* the entry of the last plain object that js_write_compact found here */
    uint32_t quotedLen;
    uint32_t atomId;
    uint16_t slot;
    uint8_t isAscii;
    uint8_t pad;
} ChJsonPropDesc;

typedef struct {
    ChJsonPropDesc *props;
    uint32_t propCount;
    uint32_t propCap;
    uint32_t shapeId;
    uint8_t populated;
    uint8_t allAsciiKeys;
    uint8_t hasToJson;     /* the shape has a property `toJSON`, also one that is not enumerable */
    uint8_t pad;
} ChJsonShapeDesc;

/* Direct-mapped descriptor cache for shared shapes (caps memory at ~20 KiB regardless of how
 * many shapes exist in the VM, instead of a dense shapeId-indexed array). */
#define CH_JSON_SHAPE_CACHE_CAP 512u
#define CH_JSON_SHAPE_INDEX(shapeId) (((shapeId) * 2654435761u) >> 23)
struct ChJsonShapeSlot {
    uint32_t shapeId;      /* valid when desc.populated != 0 (shapeId 0 is valid) */
    uint32_t useEpoch;     /* the JSON.stringify call (ChJsonCache.dictDescEpoch) that last used it */
    ChJsonShapeDesc desc;
    /* The same id as shapeId when the shape has no `toJSON`, else CH_JSON_NO_SHAPE. Correct only for an entry
     * that had a descriptor before: only such an entry is in ChJsonPropDesc.child. */
    uint32_t plainShapeId;
    uint32_t pad;
};

/* Not a shape id. */
#define CH_JSON_NO_SHAPE UINT32_MAX

/* The first value of ChJsonPropDesc.child. */
static ChJsonShapeSlot ch_json_no_slot = { .plainShapeId = CH_JSON_NO_SHAPE };

/* Descriptors of dictionary shapes (CH_SHAPE_IS_DICT). A dictionary id is not an index, so
 * these are in a small direct-mapped table. A dictionary shape gets a new id for each change
 * (LLP 0003#dictionary-shapes), so an entry is correct while its id is in the table.
 * @ref LLP 0003#dictionary-shapes -- ids come back after a wrap: ch_json_drop_dict_descs */
#define CH_JSON_DICT_DESC_CAP   256u
typedef struct {
    uint32_t shapeId;      /* 0 when the entry has no descriptor that can be used */
    uint32_t useEpoch;     /* the JSON.stringify call (ChJsonCache.dictDescEpoch) that last used it */
    ChJsonShapeDesc desc;
} ChJsonDictDesc;

#define CH_JSON_VALSTR_CAP      64u
#define CH_JSON_VALSTR_MASK     (CH_JSON_VALSTR_CAP - 1u)
#define CH_JSON_TPL_MAX_KEYS    16u
#define CH_JSON_TPL_DEPTHS      16u
#define CH_JSON_TPL_WAYS        2u

typedef struct {
    uint64_t rawLo;
    uint64_t rawHi;
    uint64_t maskLo;
    uint64_t maskHi;
    uint8_t rawLen;
    uint8_t pad[7];
} ChJsonTplKey;

typedef struct {
    uint32_t finalShapeId;
    uint16_t propCount;
    uint16_t inlineCap;
    uint32_t objCellBytes;
    uint8_t valid;
    uint8_t pad[3];
    ChJsonTplKey keys[CH_JSON_TPL_MAX_KEYS];
} ChJsonObjTemplate;

typedef struct {
    uint64_t lo;
    uint64_t hi;
    uint64_t val;
    uint32_t epoch;
    uint32_t len;
} ChJsonValStrEntry;

typedef struct {
    ChJsonTransEntry trans[CH_JSON_TRANS_CAP];
    ChJsonKeyPred nextPred[CH_JSON_PRED_CAP];
    ChJsonValStrEntry valStrs[CH_JSON_VALSTR_CAP];
    ChJsonObjTemplate objTpl[CH_JSON_TPL_DEPTHS][CH_JSON_TPL_WAYS];
    ChJsonTplKey trainKeys[CH_JSON_TPL_DEPTHS][CH_JSON_TPL_MAX_KEYS];
    uint8_t objTplVictim[CH_JSON_TPL_DEPTHS];
    uint32_t valStrEpoch;
    uint32_t padValStr;
} ChJsonParseCache;

typedef struct {
    ChJsonParseCache *parse;       /* allocated lazily on first JSON.parse */
    ChJsonShapeSlot *shapeCache;   /* CH_JSON_SHAPE_CACHE_CAP entries, allocated lazily on first JSON.stringify */
    ChJsonDictDesc *dictDescs;     /* CH_JSON_DICT_DESC_CAP entries, allocated lazily on first dict-shape stringify */
    /* Reusable warm buffers across JSON.parse / JSON.stringify calls (zero page-fault churn) */
    uint8_t *strBuf;
    size_t strBufCap;
    uint64_t *parseRoots;
    uint32_t parseRootsCap;
    /* An outermost JSON.stringify call adds 1. A call does not remove an entry that it (or a
     * call inside one of its toJSON functions) uses, because a writer keeps the pointer. */
    uint32_t dictDescEpoch;
    /* Shared shapes that have no property `toJSON` (shape id + 1, or 0): the prototypes of the
     * objects that JSON.stringify writes. */
    uint32_t lacksToJson[CH_JSON_LACKS_TOJSON_CAP];
    uint8_t strBufInUse;
    uint8_t rootsInUse;
    uint8_t padBuf[6];
} ChJsonCache;

static void ch_json_free_desc_props(ChJsonShapeDesc *desc) {
    if (desc->props) {
        for (uint32_t p = 0; p < desc->propCount; p++) free(desc->props[p].quotedKey);
        free(desc->props);
    }
    memset(desc, 0, sizeof(*desc));
}

static ChJsonCache *ch_json_get_cache(ChVmState *vm) {
    if (__builtin_expect(vm->jsonCache != NULL, 1)) {
        return (ChJsonCache *)vm->jsonCache;
    }
    ChJsonCache *c = (ChJsonCache *)calloc(1, sizeof(ChJsonCache));
    vm->jsonCache = c;
    return c;
}

static ChJsonParseCache *ch_json_get_parse_cache(ChJsonCache *c) {
    if (__builtin_expect(c->parse != NULL, 1)) {
        return c->parse;
    }
    ChJsonParseCache *pc = (ChJsonParseCache *)calloc(1, sizeof(ChJsonParseCache));
    c->parse = pc;
    return pc;
}

void ch_json_cache_destroy(ChVmState *vm) {
    if (!vm || !vm->jsonCache) return;
    ChJsonCache *c = (ChJsonCache *)vm->jsonCache;
    if (c->parse) {
        for (uint32_t i = 0; i < CH_JSON_TRANS_CAP; i++) {
            if (c->parse->trans[i].occupied && c->parse->trans[i].heapKey) {
                free(c->parse->trans[i].key.heapBytes);
            }
        }
        free(c->parse);
    }
    if (c->shapeCache) {
        for (uint32_t s = 0; s < CH_JSON_SHAPE_CACHE_CAP; s++) {
            ch_json_free_desc_props(&c->shapeCache[s].desc);
        }
        free(c->shapeCache);
    }
    if (c->dictDescs) {
        for (uint32_t d = 0; d < CH_JSON_DICT_DESC_CAP; d++) {
            ch_json_free_desc_props(&c->dictDescs[d].desc);
        }
        free(c->dictDescs);
    }
    free(c->strBuf);
    free(c->parseRoots);
    free(c);
    vm->jsonCache = NULL;
}

void ch_json_drop_dict_descs(ChVmState *vm) {
    if (!vm || !vm->jsonCache) return;
    ChJsonCache *c = (ChJsonCache *)vm->jsonCache;
    if (!c->dictDescs) return;
    /* The memory stays until the entry gets a new descriptor: a JSON.stringify call that is
     * in progress can have a pointer to it. */
    for (uint32_t d = 0; d < CH_JSON_DICT_DESC_CAP; d++) c->dictDescs[d].shapeId = 0;
}

static inline int ch_json_eq_small(const uint8_t *a, const uint8_t *b, uint32_t len) {
    if (__builtin_expect(len <= 8u, 1)) {
        if (len >= 4u) {
            uint32_t a0, b0, a1, b1;
            memcpy(&a0, a, 4u);
            memcpy(&b0, b, 4u);
            memcpy(&a1, a + len - 4u, 4u);
            memcpy(&b1, b + len - 4u, 4u);
            return ((a0 ^ b0) | (a1 ^ b1)) == 0;
        }
        for (uint32_t i = 0; i < len; i++) {
            if (a[i] != b[i]) return 0;
        }
        return 1;
    }
    if (__builtin_expect(len <= 16u, 1)) {
        uint64_t a0, b0, a1, b1;
        memcpy(&a0, a, 8u);
        memcpy(&b0, b, 8u);
        memcpy(&a1, a + len - 8u, 8u);
        memcpy(&b1, b + len - 8u, 8u);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0;
    }
    return memcmp(a, b, len) == 0;
}

static inline void ch_json_copy_bytes(uint8_t * __restrict dst, const uint8_t * __restrict src, uint32_t len) {
    if (__builtin_expect(len <= 16u, 1)) {
        if (len >= 8u) {
            uint64_t v0, v1;
            memcpy(&v0, src, 8u);
            memcpy(&v1, src + len - 8u, 8u);
            memcpy(dst, &v0, 8u);
            memcpy(dst + len - 8u, &v1, 8u);
            return;
        }
        if (len >= 4u) {
            uint32_t v0, v1;
            memcpy(&v0, src, 4u);
            memcpy(&v1, src + len - 4u, 4u);
            memcpy(dst, &v0, 4u);
            memcpy(dst + len - 4u, &v1, 4u);
            return;
        }
        for (uint32_t i = 0; i < len; i++) dst[i] = src[i];
        return;
    }
    if (__builtin_expect(len <= 64u, 1)) {
#if CH_JSON_NEON
        uint32_t i = 0;
        while (i + 16u <= len) {
            vst1q_u8(dst + i, vld1q_u8(src + i));
            i += 16u;
        }
        if (i < len) {
            vst1q_u8(dst + len - 16u, vld1q_u8(src + len - 16u));
        }
#else
        uint32_t i = 0;
        while (i + 16u <= len) {
            uint64_t v0, v1;
            memcpy(&v0, src + i, 8u);
            memcpy(&v1, src + i + 8u, 8u);
            memcpy(dst + i, &v0, 8u);
            memcpy(dst + i + 8u, &v1, 8u);
            i += 16u;
        }
        if (i < len) {
            uint64_t v0, v1;
            memcpy(&v0, src + len - 16u, 8u);
            memcpy(&v1, src + len - 8u, 8u);
            memcpy(dst + len - 16u, &v0, 8u);
            memcpy(dst + len - 8u, &v1, 8u);
        }
#endif
        return;
    }
    memcpy(dst, src, len);
}

static inline uint32_t ch_json_align8(uint32_t n) {
    return (n + 7u) & ~7u;
}

static inline uint32_t ch_json_fnv1a(const uint8_t *p, uint32_t len) {
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < len; i++) {
        h ^= p[i];
        h *= 16777619u;
    }
    return h;
}

static inline const uint8_t *ch_json_str_bytes(const uint8_t *cage, uint64_t strVal, uint32_t *outLen, uint8_t *outFlags) {
    uint32_t off = (uint32_t)strVal;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    *outLen = hdr.extra;
    if (outFlags) *outFlags = hdr.flags;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        return cage + off + sizeof(ChStringInlineCell);
    }
    if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        return ext.ptr;
    }
    *outLen = 0;
    return NULL;
}

/* =========================================================================
 * Fast JSON.parse Implementation
 * ========================================================================= */

typedef struct {
    ChVmState *vm;
    const ChJsonHostOps *host;
    ChJsonParseCache *cache;
    const uint8_t *src;
    uint32_t len;
    uint32_t pos;
    uint32_t depth;
    uint32_t dictShapes;   /* the shapes that host->releaseShapes must release */
    uint64_t tplLost;      /* bytes of nested values that templates parsed for nothing (jp_templates_pay) */

    /* GC-rooted value stack synced with vm->cTempRoots.
     * roots[0] is ALWAYS the input JSON string value! */
    uint64_t *roots;
    uint32_t rootCount;
    uint32_t rootCap;
    uint64_t inlineRoots[512];

    /* Scratch buffer for unescaping strings with backslashes */
    uint8_t *scratch;
    uint32_t scratchCap;
    uint8_t inlineScratch[512];

    char *errBuf;
    uint32_t errBufLen;
    int32_t status;
} JsonParser;

static void jp_set_err(JsonParser *p, int32_t code, const char *msg) {
    if (p->status == CH_JSON_OK) {
        p->status = code;
        if (p->errBuf && p->errBufLen > 0) {
            snprintf(p->errBuf, p->errBufLen, "%s at position %u", msg, p->pos);
        }
    }
}

static inline void jp_refresh_src(JsonParser *p) {
    uint32_t len = 0;
    p->src = ch_json_str_bytes(p->vm->cageBase, p->roots[0], &len, NULL);
    p->len = len;
}

static int jp_grow_roots(JsonParser *p, uint32_t needed) {
    uint32_t newCap = p->rootCap * 2u;
    while (newCap < needed) {
        if (newCap > (1u << 28)) return 0;
        newCap *= 2u;
    }
    uint64_t *next;
    if (p->roots == p->inlineRoots) {
        next = (uint64_t *)malloc((size_t)newCap * sizeof(uint64_t));
        if (!next) return 0;
        memcpy(next, p->inlineRoots, (size_t)p->rootCount * sizeof(uint64_t));
    } else {
        next = (uint64_t *)realloc(p->roots, (size_t)newCap * sizeof(uint64_t));
        if (!next) return 0;
    }
    p->roots = next;
    p->rootCap = newCap;
    return 1;
}

static inline int jp_push_root(JsonParser *p, uint64_t val, uint32_t *outIdx) {
    if (__builtin_expect(p->rootCount >= p->rootCap, 0)) {
        if (!jp_grow_roots(p, p->rootCount + 1u)) {
            jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
            return 0;
        }
    }
    uint32_t idx = p->rootCount++;
    p->roots[idx] = val;
    if (outIdx) *outIdx = idx;
    return 1;
}

static inline void jp_pop_roots(JsonParser *p, uint32_t mark) {
    p->rootCount = mark;
}

static int jp_ensure_scratch(JsonParser *p, uint32_t need) {
    if (__builtin_expect(need <= p->scratchCap, 1)) return 1;
    uint32_t newCap = p->scratchCap * 2u;
    while (newCap < need) newCap *= 2u;
    uint8_t *next;
    if (p->scratch == p->inlineScratch) {
        next = (uint8_t *)malloc(newCap);
        if (!next) return 0;
        memcpy(next, p->inlineScratch, p->scratchCap);
    } else {
        next = (uint8_t *)realloc(p->scratch, newCap);
        if (!next) return 0;
    }
    p->scratch = next;
    p->scratchCap = newCap;
    return 1;
}

static inline void jp_bump_valstr_epoch(ChJsonParseCache *cache) {
    uint32_t next = cache->valStrEpoch + 1u;
    if (__builtin_expect(next == 0u, 0)) {
        memset(cache->valStrs, 0, sizeof(cache->valStrs));
        next = 1u;
    }
    cache->valStrEpoch = next;
}

/* Inline nursery bump allocation with automatic GC safepoint + src refresh. */
static __attribute__((noinline)) uint32_t jp_alloc_slow(JsonParser *p, uint32_t sz, uint8_t *outIsOld) {
    ChVmState *vm = p->vm;
    vm->cTempRoots = p->roots;
    vm->cTempRootCount = p->rootCount;
    uint8_t isOld = 0;
    uint32_t res = p->host->allocBytes(vm, sz, &isOld);
    jp_bump_valstr_epoch(p->cache);
    jp_refresh_src(p);
    if (__builtin_expect(res == 0, 0)) {
        jp_set_err(p, CH_JSON_ERR_OOM, "Heap out of memory");
        return 0;
    }
    *outIsOld = isOld;
    return res;
}

static inline uint32_t jp_alloc(JsonParser *p, uint32_t rawBytes, uint8_t *outIsOld) {
    ChVmState *vm = p->vm;
    uint32_t sz = ch_json_align8(rawBytes < 8u ? 8u : rawBytes);
    uint32_t off = vm->nurseryPtr;
    if (__builtin_expect(!vm->gcStress && off + sz <= vm->nurseryEnd && off + sz >= off, 1)) {
        vm->nurseryPtr = off + sz;
        *outIsOld = (vm->allocFlags != 0u) ? 1u : 0u;
        return off;
    }
    return jp_alloc_slow(p, sz, outIsOld);
}

static inline int jp_pack_sv(JsonParser *p, uint64_t v, uint32_t *outSv) {
    ChVmState *vm = p->vm;
    if (v < CH_FIRST_TAG_BITS) {
        double d = ch_u64_to_f64(v);
        if (d >= -268435456.0 && d <= 268435455.0) {
            int32_t i = (int32_t)d;
            if ((double)i == d && !(i == 0 && signbit(d))) {
                *outSv = ((uint32_t)i << 3) | CH_STAG_SMI;
                return 1;
            }
        }
        uint8_t isOld = 0;
        uint32_t off = jp_alloc(p, (uint32_t)sizeof(ChBoxedDoubleCell), &isOld);
        if (!off) return 0;
        ChBoxedDoubleCell cell;
        cell.header.kind = CH_CELL_BOXED_DOUBLE;
        cell.header.flags = isOld ? CH_FLAG_OLD_GEN : 0;
        cell.header.aux = 0;
        cell.header.extra = 0;
        cell.value = d;
        memcpy(vm->cageBase + off, &cell, sizeof(cell));
        *outSv = off | CH_STAG_BOXED_DOUBLE;
        return 1;
    }
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT)  { *outSv = ((uint32_t)v) | CH_STAG_OBJECT;  return 1; }
    if (ptag == CH_PTAG_STRING)  { *outSv = ((uint32_t)v) | CH_STAG_STRING;  return 1; }
    if (ptag == CH_PTAG_CLOSURE) { *outSv = ((uint32_t)v) | CH_STAG_CLOSURE; return 1; }
    if (ptag == CH_PTAG_CELL)    { *outSv = ((uint32_t)v) | CH_STAG_CELL;    return 1; }
    if (v == CH_ETAG_NULL)       { *outSv = CH_SV_NULL;      return 1; }
    if (v == CH_ETAG_FALSE)      { *outSv = CH_SV_FALSE;     return 1; }
    if (v == CH_ETAG_TRUE)       { *outSv = CH_SV_TRUE;      return 1; }
    if (v == CH_ETAG_UNDEFINED)  { *outSv = CH_SV_UNDEFINED; return 1; }
    *outSv = CH_SV_EMPTY;
    return 1;
}

static inline void jp_skip_ws(JsonParser *p) {
    uint32_t i = p->pos;
    uint32_t n = p->len;
    const uint8_t * __restrict s = p->src;
    if (__builtin_expect(i < n && s[i] > ' ', 1)) return;
    while (i < n) {
        uint8_t c = s[i];
        if (c == ' ' || c == '\n' || c == '\r' || c == '\t') {
            i++;
        } else {
            break;
        }
    }
    p->pos = i;
}

static inline int jp_hex_digit(uint8_t c) {
    if (c >= '0' && c <= '9') return (int)(c - '0');
    if (c >= 'a' && c <= 'f') return (int)(c - 'a' + 10);
    if (c >= 'A' && c <= 'F') return (int)(c - 'A' + 10);
    return -1;
}

static int jp_parse_hex4(JsonParser *p, uint32_t *outCode) {
    if (p->pos + 4u > p->len) {
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Incomplete \\uXXXX escape");
        return 0;
    }
    const uint8_t *s = p->src + p->pos;
    int d0 = jp_hex_digit(s[0]);
    int d1 = jp_hex_digit(s[1]);
    int d2 = jp_hex_digit(s[2]);
    int d3 = jp_hex_digit(s[3]);
    if ((d0 | d1 | d2 | d3) < 0) {
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid hex digit in \\uXXXX escape");
        return 0;
    }
    p->pos += 4u;
    *outCode = (uint32_t)((d0 << 12) | (d1 << 8) | (d2 << 4) | d3);
    return 1;
}

static int jp_emit_utf8(JsonParser *p, uint32_t *outLen, uint32_t cp) {
    uint32_t pos = *outLen;
    if (!jp_ensure_scratch(p, pos + 4u)) {
        jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
        return 0;
    }
    uint8_t *dst = p->scratch;
    if (cp < 0x80u) {
        dst[pos++] = (uint8_t)cp;
    } else if (cp < 0x800u) {
        dst[pos++] = (uint8_t)(0xC0u | (cp >> 6));
        dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else if (cp < 0x10000u) {
        dst[pos++] = (uint8_t)(0xE0u | (cp >> 12));
        dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    } else {
        dst[pos++] = (uint8_t)(0xF0u | (cp >> 18));
        dst[pos++] = (uint8_t)(0x80u | ((cp >> 12) & 0x3Fu));
        dst[pos++] = (uint8_t)(0x80u | ((cp >> 6) & 0x3Fu));
        dst[pos++] = (uint8_t)(0x80u | (cp & 0x3Fu));
    }
    *outLen = pos;
    return 1;
}

static __attribute__((noinline)) int jp_scan_string_escaped(
    JsonParser *p,
    uint32_t start,
    uint32_t i,
    uint8_t nonAscii,
    uint8_t *outIsRaw,
    uint32_t *outStart,
    uint32_t *outByteLen,
    uint8_t *outIsAscii
) {
    const uint8_t * __restrict s = p->src;
    uint32_t n = p->len;
    /* Escaped string slow path: copy prefix into p->scratch, then unescape remainder */
    uint32_t outLen = i - start;
    if (!jp_ensure_scratch(p, outLen + 64u)) {
        jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
        return 0;
    }
    if (outLen > 0) {
        memcpy(p->scratch, s + start, outLen);
    }

    while (i < n) {
        uint8_t c = s[i];
        if (c == '"') {
            p->pos = i + 1u;
            *outIsRaw = 0;
            *outStart = 0;
            *outByteLen = outLen;
            *outIsAscii = nonAscii ? 0u : 1u;
            return 1;
        }
        if (c == '\\') {
            i++;
            if (i >= n) {
                p->pos = n;
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unterminated escape sequence");
                return 0;
            }
            uint8_t esc = s[i++];
            if (!jp_ensure_scratch(p, outLen + 8u)) {
                jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
                return 0;
            }
            switch (esc) {
                case '"':  p->scratch[outLen++] = '"';  break;
                case '\\': p->scratch[outLen++] = '\\'; break;
                case '/':  p->scratch[outLen++] = '/';  break;
                case 'b':  p->scratch[outLen++] = '\b'; break;
                case 'f':  p->scratch[outLen++] = '\f'; break;
                case 'n':  p->scratch[outLen++] = '\n'; break;
                case 'r':  p->scratch[outLen++] = '\r'; break;
                case 't':  p->scratch[outLen++] = '\t'; break;
                case 'u': {
                    p->pos = i;
                    uint32_t cp = 0;
                    if (!jp_parse_hex4(p, &cp)) return 0;
                    i = p->pos;
                    if (cp >= 0xD800u && cp <= 0xDBFFu) {
                        if (i + 6u <= n && s[i] == '\\' && s[i + 1u] == 'u') {
                            p->pos = i + 2u;
                            uint32_t lo = 0;
                            if (!jp_parse_hex4(p, &lo)) return 0;
                            if (lo >= 0xDC00u && lo <= 0xDFFFu) {
                                cp = 0x10000u + ((cp - 0xD800u) << 10) + (lo - 0xDC00u);
                                i = p->pos;
                            } else {
                                /* Lone high surrogate followed by non-low \u: emit U+FFFD and reparse */
                                cp = 0xFFFDu;
                            }
                        } else {
                            cp = 0xFFFDu;
                        }
                    } else if (cp >= 0xDC00u && cp <= 0xDFFFu) {
                        cp = 0xFFFDu;
                    }
                    if (cp >= 0x80u) nonAscii = 1;
                    if (!jp_emit_utf8(p, &outLen, cp)) return 0;
                    break;
                }
                default:
                    p->pos = i - 1u;
                    jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid escape character");
                    return 0;
            }
        } else {
            if (__builtin_expect(c < 0x20u, 0)) {
                p->pos = i;
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unescaped control character in string");
                return 0;
            }
            if (c >= 0x80u) nonAscii = 1;
            if (!jp_ensure_scratch(p, outLen + 1u)) {
                jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
                return 0;
            }
            p->scratch[outLen++] = c;
            i++;
        }
    }

    p->pos = n;
    jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unterminated string");
    return 0;
}

/*
 * Scan a JSON string starting right AFTER the opening '"'.
 * If the string has no escapes, sets *outIsRaw = 1, *outStart = startPos, *outByteLen = len
 * (caller reads directly from p->src + *outStart, zero intermediate copy!).
 * If it contains escapes, unescapes into p->scratch and sets *outIsRaw = 0, *outByteLen = len.
 */
static inline int jp_scan_string(
    JsonParser *p,
    uint8_t *outIsRaw,
    uint32_t *outStart,
    uint32_t *outByteLen,
    uint8_t *outIsAscii
) {
    const uint8_t * __restrict s = p->src;
    uint32_t n = p->len;
    uint32_t start = p->pos;
    uint32_t i = start;
    uint8_t nonAscii = 0;

#if CH_JSON_NEON
    const uint8x16_t vQuote = vdupq_n_u8('"');
    const uint8x16_t vSlash = vdupq_n_u8('\\');
    const int8x16_t vCtrlOrHi = vdupq_n_s8(0x20);
    while (i + 16u <= n) {
        uint8x16_t chunk = vld1q_u8(s + i);
        /* Signed < 0x20 matches BOTH control chars (0x00..0x1F) AND non-ASCII (>= 0x80) in 1 op */
        uint8x16_t special = vorrq_u8(
            vorrq_u8(vceqq_u8(chunk, vQuote), vceqq_u8(chunk, vSlash)),
            vcltq_s8(vreinterpretq_s8_u8(chunk), vCtrlOrHi)
        );
        uint8x8_t narrow = vshrn_n_u16(vreinterpretq_u16_u8(special), 4);
        uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrow), 0);
        if (__builtin_expect(mask != 0, 1)) {
            uint32_t off = (uint32_t)(__builtin_ctzll(mask) >> 2);
            uint32_t hit = i + off;
            uint8_t c = s[hit];
            if (__builtin_expect(c == '"', 1)) {
                p->pos = hit + 1u;
                *outIsRaw = 1;
                *outStart = start;
                *outByteLen = hit - start;
                *outIsAscii = nonAscii ? 0u : 1u;
                return 1;
            }
            if (c >= 0x80u) {
                nonAscii = 1;
                i = hit + 1u;
                while (i < n && s[i] >= 0x80u) i++;
                continue;
            }
            if (__builtin_expect(c < 0x20u, 0)) {
                p->pos = hit;
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unescaped control character in string");
                return 0;
            }
            return jp_scan_string_escaped(p, start, hit, nonAscii, outIsRaw, outStart, outByteLen, outIsAscii);
        }
        i += 16u;
    }
#endif

    while (i < n) {
        uint8_t c = s[i];
        if (c == '"') {
            p->pos = i + 1u;
            *outIsRaw = 1;
            *outStart = start;
            *outByteLen = i - start;
            *outIsAscii = nonAscii ? 0u : 1u;
            return 1;
        }
        if (c == '\\') {
            return jp_scan_string_escaped(p, start, i, nonAscii, outIsRaw, outStart, outByteLen, outIsAscii);
        }
        if (__builtin_expect(c < 0x20u, 0)) {
            p->pos = i;
            jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unescaped control character in string");
            return 0;
        }
        if (c >= 0x80u) nonAscii = 1;
        i++;
    }

    p->pos = n;
    jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unterminated string");
    return 0;
}

static inline int jp_parse_string_val(JsonParser *p, uint64_t *outVal) {
    p->pos++; /* skip opening '"' */
    uint8_t isRaw = 0;
    uint32_t start = 0;
    uint32_t byteLen = 0;
    uint8_t isAscii = 1;
    if (!jp_scan_string(p, &isRaw, &start, &byteLen, &isAscii)) return 0;

    /* Fast per-parse intern cache for repeated short ASCII value strings (<= 16 bytes).
     * Invalidated on every GC safepoint (jp_alloc_slow) so pointers are always valid and gcStress-clean. */
    ChJsonValStrEntry *cacheSlot = NULL;
    uint64_t cLo = 0, cHi = 0;
    if (__builtin_expect(isRaw && isAscii && byteLen > 0u && byteLen <= 16u && !p->vm->gcStress, 1)) {
        const uint8_t *srcBytes = p->src + start;
        if (__builtin_expect(byteLen <= 8u, 1)) {
            if (__builtin_expect(start + 8u <= p->len, 1)) {
                uint64_t w0;
                memcpy(&w0, srcBytes, 8u);
                cLo = (byteLen == 8u) ? w0 : (w0 & ((UINT64_C(1) << (byteLen * 8u)) - 1u));
            } else {
                memcpy(&cLo, srcBytes, byteLen);
            }
        } else {
            memcpy(&cLo, srcBytes, 8u);
            uint32_t rem = byteLen - 8u;
            if (__builtin_expect(start + 16u <= p->len, 1)) {
                uint64_t w1;
                memcpy(&w1, srcBytes + 8u, 8u);
                cHi = (rem == 8u) ? w1 : (w1 & ((UINT64_C(1) << (rem * 8u)) - 1u));
            } else {
                memcpy(&cHi, srcBytes + 8u, rem);
            }
        }
        uint32_t h = (uint32_t)((cLo ^ (cLo >> 32) ^ cHi ^ (cHi >> 32)) * 2654435761u) ^ (byteLen * 2246822519u);
        cacheSlot = &p->cache->valStrs[(h ^ (h >> 16)) & CH_JSON_VALSTR_MASK];
        uint32_t ep = p->cache->valStrEpoch;
        if (__builtin_expect(cacheSlot->epoch == ep && cacheSlot->len == byteLen && cacheSlot->lo == cLo && cacheSlot->hi == cHi, 1)) {
            *outVal = cacheSlot->val;
            return 1;
        }
    }

    uint8_t isOld = 0;
    uint32_t cellBytes = (uint32_t)sizeof(ChStringInlineCell) + byteLen;
    uint32_t off = jp_alloc(p, cellBytes, &isOld);
    if (!off) return 0;

    /* Note: jp_alloc may have triggered GC and moved p->src! Re-read from p->src + start if raw. */
    const uint8_t *bytes = isRaw ? (p->src + start) : p->scratch;
    uint8_t flags = (isOld ? CH_FLAG_OLD_GEN : 0u) | (isAscii ? CH_FLAG_ASCII : 0u);
    ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, flags, 0, byteLen }, 0, 0 };
    uint8_t *dst = p->vm->cageBase + off;
    memcpy(dst, &hdr, sizeof(hdr));
    if (byteLen > 0) {
        ch_json_copy_bytes(dst + sizeof(ChStringInlineCell), bytes, byteLen);
    }
    uint64_t resVal = CH_PTAG_STRING | (uint64_t)off;
    if (cacheSlot) {
        cacheSlot->lo = cLo;
        cacheSlot->hi = cHi;
        cacheSlot->val = resVal;
        cacheSlot->len = byteLen;
        cacheSlot->epoch = p->cache->valStrEpoch;
    }
    *outVal = resVal;
    return 1;
}

static __attribute__((noinline)) int jp_parse_number_slow(JsonParser *p, uint32_t start, uint32_t end, uint64_t *outVal) {
    uint32_t tokLen = end - start;
    char stackBuf[128];
    char *numBuf = stackBuf;
    if (__builtin_expect(tokLen >= sizeof(stackBuf), 0)) {
        numBuf = (char *)malloc(tokLen + 1u);
        if (!numBuf) {
            jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
            return 0;
        }
    }
    memcpy(numBuf, p->src + start, tokLen);
    numBuf[tokLen] = '\0';
    char *endPtr = NULL;
    double d = strtod(numBuf, &endPtr);
    if (numBuf != stackBuf) free(numBuf);
    *outVal = ch_f64_to_u64(d);
    return 1;
}

/* Exact IEEE-754 binary64 powers of 10 (5^22 < 2^53, so 10^0..10^22 have zero rounding error). */
static const double jp_pow10_exact[23] = {
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
};

#ifdef __SIZEOF_INT128__
typedef struct {
    uint64_t hi;
    uint64_t lo;
    int32_t e5;
} JpPow5Entry;

/* 128-bit truncated significands of 5^q normalized into [2^127, 2^128) for q in [-22, 22].
 * Covers 100% of fixed-point ECMA-262 Number::toString outputs (up to 19 significant digits). */
static const JpPow5Entry jp_pow5_tbl[45] = {
    { UINT64_C(0xf1c90080baf72cb1), UINT64_C(0x5324c68b12dd6338),  -52 }, /* q=-22 */
    { UINT64_C(0x971da05074da7bee), UINT64_C(0xd3f6fc16ebca5e03),  -49 }, /* q=-21 */
    { UINT64_C(0xbce5086492111aea), UINT64_C(0x88f4bb1ca6bcf584),  -47 }, /* q=-20 */
    { UINT64_C(0xec1e4a7db69561a5), UINT64_C(0x2b31e9e3d06c32e5),  -45 }, /* q=-19 */
    { UINT64_C(0x9392ee8e921d5d07), UINT64_C(0x3aff322e62439fcf),  -42 }, /* q=-18 */
    { UINT64_C(0xb877aa3236a4b449), UINT64_C(0x09befeb9fad487c2),  -40 }, /* q=-17 */
    { UINT64_C(0xe69594bec44de15b), UINT64_C(0x4c2ebe687989a9b3),  -38 }, /* q=-16 */
    { UINT64_C(0x901d7cf73ab0acd9), UINT64_C(0x0f9d37014bf60a10),  -35 }, /* q=-15 */
    { UINT64_C(0xb424dc35095cd80f), UINT64_C(0x538484c19ef38c94),  -33 }, /* q=-14 */
    { UINT64_C(0xe12e13424bb40e13), UINT64_C(0x2865a5f206b06fb9),  -31 }, /* q=-13 */
    { UINT64_C(0x8cbccc096f5088cb), UINT64_C(0xf93f87b7442e45d3),  -28 }, /* q=-12 */
    { UINT64_C(0xafebff0bcb24aafe), UINT64_C(0xf78f69a51539d748),  -26 }, /* q=-11 */
    { UINT64_C(0xdbe6fecebdedd5be), UINT64_C(0xb573440e5a884d1b),  -24 }, /* q=-10 */
    { UINT64_C(0x89705f4136b4a597), UINT64_C(0x31680a88f8953030),  -21 }, /* q= -9 */
    { UINT64_C(0xabcc77118461cefc), UINT64_C(0xfdc20d2b36ba7c3d),  -19 }, /* q= -8 */
    { UINT64_C(0xd6bf94d5e57a42bc), UINT64_C(0x3d32907604691b4c),  -17 }, /* q= -7 */
    { UINT64_C(0x8637bd05af6c69b5), UINT64_C(0xa63f9a49c2c1b10f),  -14 }, /* q= -6 */
    { UINT64_C(0xa7c5ac471b478423), UINT64_C(0x0fcf80dc33721d53),  -12 }, /* q= -5 */
    { UINT64_C(0xd1b71758e219652b), UINT64_C(0xd3c36113404ea4a8),  -10 }, /* q= -4 */
    { UINT64_C(0x83126e978d4fdf3b), UINT64_C(0x645a1cac083126e9),   -7 }, /* q= -3 */
    { UINT64_C(0xa3d70a3d70a3d70a), UINT64_C(0x3d70a3d70a3d70a3),   -5 }, /* q= -2 */
    { UINT64_C(0xcccccccccccccccc), UINT64_C(0xcccccccccccccccc),   -3 }, /* q= -1 */
    { UINT64_C(0x8000000000000000), UINT64_C(0x0000000000000000),    0 }, /* q= +0 */
    { UINT64_C(0xa000000000000000), UINT64_C(0x0000000000000000),    2 }, /* q= +1 */
    { UINT64_C(0xc800000000000000), UINT64_C(0x0000000000000000),    4 }, /* q= +2 */
    { UINT64_C(0xfa00000000000000), UINT64_C(0x0000000000000000),    6 }, /* q= +3 */
    { UINT64_C(0x9c40000000000000), UINT64_C(0x0000000000000000),    9 }, /* q= +4 */
    { UINT64_C(0xc350000000000000), UINT64_C(0x0000000000000000),   11 }, /* q= +5 */
    { UINT64_C(0xf424000000000000), UINT64_C(0x0000000000000000),   13 }, /* q= +6 */
    { UINT64_C(0x9896800000000000), UINT64_C(0x0000000000000000),   16 }, /* q= +7 */
    { UINT64_C(0xbebc200000000000), UINT64_C(0x0000000000000000),   18 }, /* q= +8 */
    { UINT64_C(0xee6b280000000000), UINT64_C(0x0000000000000000),   20 }, /* q= +9 */
    { UINT64_C(0x9502f90000000000), UINT64_C(0x0000000000000000),   23 }, /* q=+10 */
    { UINT64_C(0xba43b74000000000), UINT64_C(0x0000000000000000),   25 }, /* q=+11 */
    { UINT64_C(0xe8d4a51000000000), UINT64_C(0x0000000000000000),   27 }, /* q=+12 */
    { UINT64_C(0x9184e72a00000000), UINT64_C(0x0000000000000000),   30 }, /* q=+13 */
    { UINT64_C(0xb5e620f480000000), UINT64_C(0x0000000000000000),   32 }, /* q=+14 */
    { UINT64_C(0xe35fa931a0000000), UINT64_C(0x0000000000000000),   34 }, /* q=+15 */
    { UINT64_C(0x8e1bc9bf04000000), UINT64_C(0x0000000000000000),   37 }, /* q=+16 */
    { UINT64_C(0xb1a2bc2ec5000000), UINT64_C(0x0000000000000000),   39 }, /* q=+17 */
    { UINT64_C(0xde0b6b3a76400000), UINT64_C(0x0000000000000000),   41 }, /* q=+18 */
    { UINT64_C(0x8ac7230489e80000), UINT64_C(0x0000000000000000),   44 }, /* q=+19 */
    { UINT64_C(0xad78ebc5ac620000), UINT64_C(0x0000000000000000),   46 }, /* q=+20 */
    { UINT64_C(0xd8d726b7177a8000), UINT64_C(0x0000000000000000),   48 }, /* q=+21 */
    { UINT64_C(0x878678326eac9000), UINT64_C(0x0000000000000000),   51 }, /* q=+22 */
};
#endif

static inline int jp_fast_decimal_to_double(uint64_t mant, int32_t q, int neg, double *out) {
    if (mant == 0u) {
        *out = neg ? -0.0 : 0.0;
        return 1;
    }
    if (__builtin_expect(q < -22 || q > 22, 0)) return 0;
    if (mant <= UINT64_C(9007199254740991)) {
        double d = (q == 0)
            ? (double)mant
            : (q > 0
                ? ((double)mant * jp_pow10_exact[q])
                : ((double)mant / jp_pow10_exact[-q]));
        if (neg) d = -d;
        *out = d;
        return 1;
    }
#ifdef __SIZEOF_INT128__
    int lz = __builtin_clzll(mant);
    uint64_t w = mant << lz;
    const JpPow5Entry *e = &jp_pow5_tbl[q + 22];
    __uint128_t p1 = (__uint128_t)w * (__uint128_t)e->hi;
    uint64_t hi = (uint64_t)(p1 >> 64);
    uint64_t lo = (uint64_t)p1;
    __uint128_t p2 = (__uint128_t)w * (__uint128_t)e->lo;
    uint64_t mid = (uint64_t)(p2 >> 64);
    uint64_t newLo = lo + mid;
    if (newLo < lo) hi++;
    lo = newLo;

    uint32_t upperbit = (uint32_t)(hi >> 63);
    uint32_t shift = upperbit + 10u;
    uint64_t sig = hi >> shift;
    uint64_t mask = (UINT64_C(1) << shift) - 1u;
    uint64_t rem = hi & mask;
    uint64_t half = UINT64_C(1) << (shift - 1u);

    if (__builtin_expect((rem == half && lo == 0u) ||
                         (rem == half - 1u && lo >= UINT64_C(0xFFFFFFFFFFFFFFFE)), 0)) {
        return 0;
    }
    int32_t exp2 = 63 + (int32_t)upperbit + q - lz + e->e5;
    if (rem >= half) {
        sig++;
        if (sig == (UINT64_C(1) << 53)) {
            sig >>= 1;
            exp2++;
        }
    }
    uint64_t bits = ((uint64_t)(neg ? 1u : 0u) << 63) |
                    ((uint64_t)(exp2 + 1023) << 52) |
                    (sig & UINT64_C(0x000FFFFFFFFFFFFF));
    memcpy(out, &bits, sizeof(bits));
    return 1;
#else
    return 0;
#endif
}

static inline int jp_parse_number(JsonParser *p, uint64_t *outVal) {
    const uint8_t * __restrict s = p->src;
    uint32_t n = p->len;
    uint32_t start = p->pos;
    uint32_t i = start;
    int neg = 0;

    if (i < n && s[i] == '-') {
        neg = 1;
        i++;
    }
    if (__builtin_expect(i >= n, 0)) {
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unexpected end in number");
        return 0;
    }

    uint64_t mant = 0;
    uint32_t sigDigits = 0;
    int exact = 1;

    if (s[i] == '0') {
        i++;
        if (__builtin_expect(i < n && s[i] >= '0' && s[i] <= '9', 0)) {
            p->pos = i;
            jp_set_err(p, CH_JSON_ERR_SYNTAX, "Leading zero in number");
            return 0;
        }
    } else if (__builtin_expect(s[i] >= '1' && s[i] <= '9', 1)) {
        while (i < n && (uint32_t)(s[i] - '0') <= 9u) {
            if (sigDigits < 19u) {
                mant = mant * 10u + (uint64_t)(s[i] - '0');
                sigDigits++;
            } else {
                exact = 0;
            }
            i++;
        }
    } else {
        p->pos = i;
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid number");
        return 0;
    }

    /* Fast exact integer path (covers 100% of integers up to 19 digits, including SMIs) */
    if (__builtin_expect(i >= n || (s[i] != '.' && s[i] != 'e' && s[i] != 'E'), 1)) {
        p->pos = i;
        if (__builtin_expect(exact, 1)) {
            double d = neg ? ((mant == 0) ? -0.0 : -(double)mant) : (double)mant;
            *outVal = ch_f64_to_u64(d);
            return 1;
        }
        return jp_parse_number_slow(p, start, i, outVal);
    }

    int32_t fracExp = 0;
    if (i < n && s[i] == '.') {
        i++;
        if (__builtin_expect(i >= n || (uint32_t)(s[i] - '0') > 9u, 0)) {
            p->pos = i;
            jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected digit after decimal point");
            return 0;
        }
        while (i < n && (uint32_t)(s[i] - '0') <= 9u) {
            uint32_t dig = (uint32_t)(s[i] - '0');
            if (mant == 0u && dig == 0u) {
                if (fracExp > -1000) fracExp--;
            } else if (sigDigits < 19u) {
                mant = mant * 10u + (uint64_t)dig;
                sigDigits++;
                if (fracExp > -1000) fracExp--;
            } else {
                exact = 0;
            }
            i++;
        }
    }

    int32_t expVal = 0;
    int expNeg = 0;
    if (i < n && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        if (i < n && (s[i] == '+' || s[i] == '-')) {
            expNeg = (s[i] == '-');
            i++;
        }
        if (__builtin_expect(i >= n || (uint32_t)(s[i] - '0') > 9u, 0)) {
            p->pos = i;
            jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected digit in exponent");
            return 0;
        }
        while (i < n && (uint32_t)(s[i] - '0') <= 9u) {
            if (expVal < 10000) expVal = expVal * 10 + (int32_t)(s[i] - '0');
            i++;
        }
    }

    p->pos = i;
    if (__builtin_expect(exact, 1)) {
        int32_t totalExp = (expNeg ? -expVal : expVal) + fracExp;
        double d;
        if (__builtin_expect(jp_fast_decimal_to_double(mant, totalExp, neg, &d), 1)) {
            *outVal = ch_f64_to_u64(d);
            return 1;
        }
    }
    return jp_parse_number_slow(p, start, i, outVal);
}

static inline int jp_lookup_transition(
    JsonParser *p,
    uint32_t parentShapeId,
    const uint8_t *keyBytes,
    uint32_t keyLen,
    uint32_t *outNextShape,
    uint32_t *outSlot
) {
    uint32_t h = ch_json_fnv1a(keyBytes, keyLen);
    uint32_t idx = (h ^ (parentShapeId * 2654435761u)) & CH_JSON_TRANS_MASK;
    ChJsonTransEntry *e = &p->cache->trans[idx];

    if (__builtin_expect(
            e->occupied &&
            e->parentShapeId == parentShapeId &&
            e->keyHash == h &&
            e->keyLen == keyLen, 1)) {
        const uint8_t *stored = e->heapKey ? e->key.heapBytes : e->key.inlineBytes;
        if (__builtin_expect(keyLen == 0 || memcmp(stored, keyBytes, keyLen) == 0, 1)) {
            *outNextShape = e->nextShapeId;
            *outSlot = e->slot;
            return 1;
        }
    }

    uint32_t nextShape = 0;
    uint32_t slot = 0;
    const int32_t kept = p->host->shapeTransition(p->vm, parentShapeId, keyBytes, keyLen, &nextShape, &slot);
    if (kept < 0) {
        jp_set_err(p, CH_JSON_ERR_OOM, "Shape transition failed");
        return 0;
    }
    if (__builtin_expect(CH_SHAPE_IS_DICT(parentShapeId) || CH_SHAPE_IS_DICT(nextShape), 0)) {
        p->dictShapes += (uint32_t)kept;
        /* A dictionary shape belongs to the one object that is parsed now: the transition must
         * not go to the cache, which gives the next shape to other objects (CH_SHAPE_IS_DICT). */
        *outNextShape = nextShape;
        *outSlot = slot;
        return 1;
    }

    /* Populate / replace direct-mapped cache entry */
    if (e->occupied && e->heapKey) {
        free(e->key.heapBytes);
        e->heapKey = 0;
    }
    e->parentShapeId = parentShapeId;
    e->keyHash = h;
    e->nextShapeId = nextShape;
    e->slot = (uint16_t)slot; /* a slot of a shared shape is below 65,535 */
    e->keyLen = (uint16_t)(keyLen > 0xFFFFu ? 0xFFFFu : keyLen);
    if (keyLen <= CH_JSON_INLINE_KEY_MAX) {
        if (keyLen > 0) memcpy(e->key.inlineBytes, keyBytes, keyLen);
        e->heapKey = 0;
        e->occupied = 1;
    } else if (keyLen <= 0xFFFFu) {
        uint8_t *copy = (uint8_t *)malloc(keyLen);
        if (copy) {
            memcpy(copy, keyBytes, keyLen);
            e->key.heapBytes = copy;
            e->heapKey = 1;
            e->occupied = 1;
        } else {
            e->occupied = 0;
        }
    } else {
        e->occupied = 0;
    }

    *outNextShape = nextShape;
    *outSlot = slot;
    return 1;
}

static inline int jp_needs_box_double(uint64_t v) {
    if (v >= CH_FIRST_TAG_BITS) return 0;
    double d = ch_u64_to_f64(v);
    if (d >= -268435456.0 && d <= 268435455.0) {
        int32_t i = (int32_t)d;
        if ((double)i == d && !(i == 0 && signbit(d))) return 0;
    }
    return 1;
}

static inline uint32_t jp_pack_sv_noalloc(uint64_t v) {
    if (v < CH_FIRST_TAG_BITS) {
        int32_t i = (int32_t)ch_u64_to_f64(v);
        return ((uint32_t)i << 3) | CH_STAG_SMI;
    }
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT)  return ((uint32_t)v) | CH_STAG_OBJECT;
    if (ptag == CH_PTAG_STRING)  return ((uint32_t)v) | CH_STAG_STRING;
    if (ptag == CH_PTAG_CLOSURE) return ((uint32_t)v) | CH_STAG_CLOSURE;
    if (ptag == CH_PTAG_CELL)    return ((uint32_t)v) | CH_STAG_CELL;
    if (v == CH_ETAG_NULL)       return CH_SV_NULL;
    if (v == CH_ETAG_FALSE)      return CH_SV_FALSE;
    if (v == CH_ETAG_TRUE)       return CH_SV_TRUE;
    if (v == CH_ETAG_UNDEFINED)  return CH_SV_UNDEFINED;
    return CH_SV_EMPTY;
}

static inline int jp_parse_value(JsonParser *p, uint64_t *outVal);

static int jp_parse_array(JsonParser *p, uint64_t *outVal) {
    if (++p->depth > CH_JSON_MAX_DEPTH) {
        jp_set_err(p, CH_JSON_ERR_DEPTH, "Maximum JSON nesting depth exceeded");
        return 0;
    }
    p->pos++; /* skip '[' */
    jp_skip_ws(p);

    uint32_t base = p->rootCount;
    uint8_t allNumbers = 1;
    uint8_t hasBoxedDouble = 0;

    if (p->pos < p->len && p->src[p->pos] == ']') {
        p->pos++;
        allNumbers = 0;
    } else {
        for (;;) {
            if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
                jp_skip_ws(p);
            }
            uint64_t elem = CH_ETAG_UNDEFINED;
            if (__builtin_expect(p->pos < p->len && p->src[p->pos] == '"', 1)) {
                if (!jp_parse_string_val(p, &elem)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                allNumbers = 0;
            } else {
                if (!jp_parse_value(p, &elem)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                if (elem >= CH_FIRST_TAG_BITS) {
                    allNumbers = 0;
                } else if (jp_needs_box_double(elem)) {
                    hasBoxedDouble = 1;
                }
            }
            if (!jp_push_root(p, elem, NULL)) {
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
            if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
                jp_skip_ws(p);
            }
            if (__builtin_expect(p->pos >= p->len, 0)) {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unterminated array");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
            uint8_t c = p->src[p->pos];
            if (c == ',') {
                p->pos++;
            } else if (c == ']') {
                p->pos++;
                break;
            } else {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected ',' or ']' in array");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
        }
    }

    uint32_t count = p->rootCount - base;
    uint32_t cap = count < 4u ? 4u : count;
    ChVmState *vm = p->vm;

    if (allNumbers && count > 0) {
        uint8_t stOld = 0;
        uint32_t stOff = jp_alloc(p, (uint32_t)sizeof(ChDoubleArrayCell) + cap * 8u, &stOld);
        if (!stOff) { jp_pop_roots(p, base); p->depth--; return 0; }
        ChDoubleArrayCell stHdr = { { CH_CELL_DOUBLE_ARRAY, stOld ? CH_FLAG_OLD_GEN : 0u, 0, cap }, count, 0 };
        uint8_t *stRaw = vm->cageBase + stOff;
        memcpy(stRaw, &stHdr, sizeof(stHdr));
        double *dst = (double *)(stRaw + sizeof(ChDoubleArrayCell));
        for (uint32_t i = 0; i < count; i++) {
            dst[i] = ch_u64_to_f64(p->roots[base + i]);
        }

        uint32_t stRootIdx = 0;
        if (!jp_push_root(p, CH_PTAG_OBJECT | (uint64_t)stOff, &stRootIdx)) {
            jp_pop_roots(p, base); p->depth--; return 0;
        }
        uint8_t arrOld = 0;
        uint32_t arrOff = jp_alloc(p, (uint32_t)sizeof(ChArrayCell), &arrOld);
        if (!arrOff) { jp_pop_roots(p, base); p->depth--; return 0; }
        stOff = (uint32_t)p->roots[stRootIdx];

        ChArrayCell arrCell;
        arrCell.header.kind = CH_CELL_ARRAY;
        arrCell.header.flags = arrOld ? CH_FLAG_OLD_GEN : 0u;
        arrCell.header.aux = CH_ELEM_PACKED_DOUBLE;
        arrCell.header.extra = count;
        arrCell.storage = stOff;
        arrCell.proto = vm->arrayProto;
        memcpy(vm->cageBase + arrOff, &arrCell, sizeof(arrCell));
        if (__builtin_expect(arrOld, 0)) {
            ch_check_write_barrier(vm, arrOff, stOff | CH_STAG_OBJECT);
            if (vm->arrayProto) ch_check_write_barrier(vm, arrOff, vm->arrayProto | CH_STAG_OBJECT);
        }

        jp_pop_roots(p, base);
        p->depth--;
        *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
        return 1;
    }

    /* CH_ELEM_PACKED_SV array: fused single nursery bump when no boxed doubles and nursery has room */
    if (__builtin_expect(!hasBoxedDouble && !vm->gcStress, 1)) {
        uint32_t stSz = ch_json_align8((uint32_t)sizeof(ChSmallValueArrayCell) + cap * 4u);
        uint32_t arrSz = ch_json_align8((uint32_t)sizeof(ChArrayCell));
        uint32_t totalSz = stSz + arrSz;
        uint32_t stOff = vm->nurseryPtr;
        if (__builtin_expect(totalSz >= stSz && stOff + totalSz <= vm->nurseryEnd && stOff + totalSz >= stOff, 1)) {
            vm->nurseryPtr = stOff + totalSz;
            uint32_t arrOff = stOff + stSz;
            uint8_t *cage = vm->cageBase;
            uint8_t aFlags = vm->allocFlags;
            ChSmallValueArrayCell stHdr = { { CH_CELL_SV_ARRAY, aFlags, 0, cap }, count, 0 };
            memcpy(cage + stOff, &stHdr, sizeof(stHdr));
            uint32_t *slots = (uint32_t *)(cage + stOff + sizeof(ChSmallValueArrayCell));
            const uint64_t *vals = p->roots + base;
            for (uint32_t i = 0; i < count; i++) {
                slots[i] = jp_pack_sv_noalloc(vals[i]);
            }
            ChArrayCell arrCell;
            arrCell.header.kind = CH_CELL_ARRAY;
            arrCell.header.flags = aFlags;
            arrCell.header.aux = CH_ELEM_PACKED_SV;
            arrCell.header.extra = count;
            arrCell.storage = stOff;
            arrCell.proto = vm->arrayProto;
            memcpy(cage + arrOff, &arrCell, sizeof(arrCell));
            jp_pop_roots(p, base);
            p->depth--;
            *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
            return 1;
        }
    }

    /* General CH_ELEM_PACKED_SV array path */
    uint8_t stOld = 0;
    uint32_t stOff = jp_alloc(p, (uint32_t)sizeof(ChSmallValueArrayCell) + cap * 4u, &stOld);
    if (!stOff) { jp_pop_roots(p, base); p->depth--; return 0; }

    uint32_t stRootIdx = 0;
    if (__builtin_expect(!hasBoxedDouble, 1)) {
        /* GC-free tight packing loop */
        ChSmallValueArrayCell stHdr = { { CH_CELL_SV_ARRAY, stOld ? CH_FLAG_OLD_GEN : 0u, 0, cap }, count, 0 };
        uint8_t *stRaw = vm->cageBase + stOff;
        memcpy(stRaw, &stHdr, sizeof(stHdr));
        uint32_t *slots = (uint32_t *)(stRaw + sizeof(ChSmallValueArrayCell));
        const uint64_t *vals = p->roots + base;
        if (__builtin_expect(!stOld, 1)) {
            for (uint32_t i = 0; i < count; i++) {
                slots[i] = jp_pack_sv_noalloc(vals[i]);
            }
        } else {
            for (uint32_t i = 0; i < count; i++) {
                uint32_t sv = jp_pack_sv_noalloc(vals[i]);
                slots[i] = sv;
                ch_check_write_barrier(vm, stOff, sv);
            }
        }
        if (!jp_push_root(p, CH_PTAG_OBJECT | (uint64_t)stOff, &stRootIdx)) {
            jp_pop_roots(p, base); p->depth--; return 0;
        }
    } else {
        ChSmallValueArrayCell stHdr = { { CH_CELL_SV_ARRAY, stOld ? CH_FLAG_OLD_GEN : 0u, 0, cap }, 0, 0 };
        memcpy(vm->cageBase + stOff, &stHdr, sizeof(stHdr));
        if (!jp_push_root(p, CH_PTAG_OBJECT | (uint64_t)stOff, &stRootIdx)) {
            jp_pop_roots(p, base); p->depth--; return 0;
        }
        for (uint32_t i = 0; i < count; i++) {
            uint32_t sv = CH_SV_UNDEFINED;
            if (!jp_pack_sv(p, p->roots[base + i], &sv)) {
                jp_pop_roots(p, base); p->depth--; return 0;
            }
            stOff = (uint32_t)p->roots[stRootIdx];
            uint8_t *stRaw = vm->cageBase + stOff;
            memcpy(stRaw + sizeof(ChSmallValueArrayCell) + i * 4u, &sv, sizeof(sv));
            uint32_t newLen = i + 1u;
            memcpy(stRaw + offsetof(ChSmallValueArrayCell, len), &newLen, sizeof(newLen));
            ch_check_write_barrier(vm, stOff, sv);
        }
    }

    uint8_t arrOld = 0;
    uint32_t arrOff = jp_alloc(p, (uint32_t)sizeof(ChArrayCell), &arrOld);
    if (!arrOff) { jp_pop_roots(p, base); p->depth--; return 0; }
    stOff = (uint32_t)p->roots[stRootIdx];

    ChArrayCell arrCell;
    arrCell.header.kind = CH_CELL_ARRAY;
    arrCell.header.flags = arrOld ? CH_FLAG_OLD_GEN : 0u;
    arrCell.header.aux = CH_ELEM_PACKED_SV;
    arrCell.header.extra = count;
    arrCell.storage = stOff;
    arrCell.proto = vm->arrayProto;
    memcpy(vm->cageBase + arrOff, &arrCell, sizeof(arrCell));
    if (__builtin_expect(arrOld, 0)) {
        ch_check_write_barrier(vm, arrOff, stOff | CH_STAG_OBJECT);
        if (vm->arrayProto) ch_check_write_barrier(vm, arrOff, vm->arrayProto | CH_STAG_OBJECT);
    }

    jp_pop_roots(p, base);
    p->depth--;
    *outVal = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

static __attribute__((noinline)) void jp_materialize_local_roots(
    JsonParser *p,
    uint32_t base,
    uint32_t count,
    const uint32_t *localSvs
) {
    const uint8_t *cage = p->vm->cageBase;
    uint32_t lim = count < 32u ? count : 32u;
    for (uint32_t k = 0; k < lim; k++) {
        if (p->roots[base + k] == CH_ETAG_EMPTY && localSvs[k] != CH_SV_EMPTY) {
            p->roots[base + k] = ch_unpack_sv(cage, localSvs[k]);
        }
    }
}

static int jp_parse_object(JsonParser *p, uint64_t *outVal);

/* A template that does not match after a nested value makes the parser read that value again, and each
 * level can do that. Without a limit, the time grows exponentially with the depth of the text. */
static inline int jp_templates_pay(const JsonParser *p) {
    return p->tplLost <= (uint64_t)p->len + 4096u;
}

/*
 * Fast object-template parser: matches a full sequence of 1..16 raw keys (<= 16 bytes each)
 * in CPU registers with zero hash lookups, zero root-stack traffic, and one inline nursery bump.
 * Falls back cleanly to general jp_parse_object on any mismatch, whitespace, escape, or GC.
 * Returns 1 on hit, 0 on fallback miss (p->pos restored), -1 on hard syntax/OOM error.
 */
static __attribute__((noinline)) int jp_parse_object_template(
    JsonParser *p,
    const ChJsonObjTemplate * __restrict tpl,
    uint32_t objContentPos,
    uint64_t *outVal
) {
    const uint8_t *s = p->src;
    uint32_t n = p->len;
    uint32_t pos = objContentPos;
    uint32_t startEpoch = p->cache->valStrEpoch;
    uint32_t propCount = (uint32_t)tpl->propCount;
    uint32_t nestedEnd = objContentPos;   /* the end of the last nested value */
    uint32_t svs[CH_JSON_TPL_MAX_KEYS];

    for (uint32_t k = 0; k < propCount; k++) {
        const ChJsonTplKey *tk = &tpl->keys[k];
        uint64_t w0, w1;
        if (__builtin_expect(pos + 16u <= n, 1)) {
            memcpy(&w0, s + pos, 8u);
            memcpy(&w1, s + pos + 8u, 8u);
        } else {
            /* The last keys of a short text: the bytes after its end read as 0, which no key has. */
            if (__builtin_expect(pos >= n || n < 16u, 0)) goto miss;
            const uint32_t skip = (pos + 16u - n) * 8u;
            memcpy(&w0, s + n - 16u, 8u);
            memcpy(&w1, s + n - 8u, 8u);
            w0 = skip < 64u ? (w0 >> skip) | (w1 << (64u - skip)) : w1 >> (skip - 64u);
            w1 = skip < 64u ? w1 >> skip : 0u;
        }
        if (__builtin_expect((((w0 ^ tk->rawLo) & tk->maskLo) | ((w1 ^ tk->rawHi) & tk->maskHi)) != 0ULL, 0)) {
            goto miss;
        }
        pos += (uint32_t)tk->rawLen;
        if (__builtin_expect(pos >= n, 0)) goto miss;

        uint8_t vc = s[pos];
        if ((uint32_t)(vc - '0') <= 9u || vc == '-') {
            int neg = 0;
            if (vc == '-') {
                neg = 1;
                pos++;
                if (__builtin_expect(pos >= n, 0)) goto miss;
                vc = s[pos];
                if (__builtin_expect((uint32_t)(vc - '0') > 9u, 0)) goto miss;
            }
            uint64_t mant = 0;
            uint32_t sigDigits = 0;
            if (vc == '0') {
                pos++;
                if (__builtin_expect(pos < n && (uint32_t)(s[pos] - '0') <= 9u, 0)) goto miss;
            } else {
                mant = (uint64_t)(vc - '0');
                sigDigits = 1u;
                pos++;
                while (pos < n && (uint32_t)(s[pos] - '0') <= 9u && sigDigits < 19u) {
                    mant = mant * 10u + (uint64_t)(s[pos] - '0');
                    sigDigits++;
                    pos++;
                }
                if (__builtin_expect(pos < n && (uint32_t)(s[pos] - '0') <= 9u, 0)) goto miss;
            }
            if (__builtin_expect(pos < n && (s[pos] == ',' || s[pos] == '}'), 1)) {
                if (__builtin_expect(!neg && mant <= 268435455u, 1)) {
                    svs[k] = ((uint32_t)mant << 3) | CH_STAG_SMI;
                } else if (neg && mant > 0u && mant <= 268435456u) {
                    int32_t sval = -(int32_t)mant;
                    svs[k] = ((uint32_t)sval << 3) | CH_STAG_SMI;
                } else {
                    double d = neg ? ((mant == 0u) ? -0.0 : -(double)mant) : (double)mant;
                    ChVmState *vmBox = p->vm;
                    uint32_t boxOff = vmBox->nurseryPtr;
                    if (__builtin_expect(boxOff + 16u > vmBox->nurseryEnd || boxOff + 16u < boxOff, 0)) goto miss;
                    vmBox->nurseryPtr = boxOff + 16u;
                    ChBoxedDoubleCell bd = { { CH_CELL_BOXED_DOUBLE, vmBox->allocFlags, 0u, 0u }, d };
                    memcpy(vmBox->cageBase + boxOff, &bd, sizeof(bd));
                    svs[k] = boxOff | CH_STAG_BOXED_DOUBLE;
                }
            } else if (pos < n && (s[pos] == '.' || s[pos] == 'e' || s[pos] == 'E')) {
                int32_t fracExp = 0;
                if (s[pos] == '.') {
                    pos++;
                    if (__builtin_expect(pos >= n || (uint32_t)(s[pos] - '0') > 9u, 0)) goto miss;
                    while (pos < n && (uint32_t)(s[pos] - '0') <= 9u) {
                        uint32_t dig = (uint32_t)(s[pos] - '0');
                        if (mant == 0u && dig == 0u) {
                            if (fracExp > -1000) fracExp--;
                        } else if (sigDigits < 19u) {
                            mant = mant * 10u + (uint64_t)dig;
                            sigDigits++;
                            if (fracExp > -1000) fracExp--;
                        } else {
                            goto miss;
                        }
                        pos++;
                    }
                }
                int32_t expVal = 0;
                int expNeg = 0;
                if (pos < n && (s[pos] == 'e' || s[pos] == 'E')) {
                    pos++;
                    if (pos < n && (s[pos] == '+' || s[pos] == '-')) {
                        expNeg = (s[pos] == '-');
                        pos++;
                    }
                    if (__builtin_expect(pos >= n || (uint32_t)(s[pos] - '0') > 9u, 0)) goto miss;
                    while (pos < n && (uint32_t)(s[pos] - '0') <= 9u) {
                        if (expVal < 10000) expVal = expVal * 10 + (int32_t)(s[pos] - '0');
                        pos++;
                    }
                }
                if (__builtin_expect(pos >= n || (s[pos] != ',' && s[pos] != '}'), 0)) goto miss;
                double d;
                int32_t totalExp = (expNeg ? -expVal : expVal) + fracExp;
                if (__builtin_expect(!jp_fast_decimal_to_double(mant, totalExp, neg, &d), 0)) goto miss;
                if (d >= -268435456.0 && d <= 268435455.0) {
                    int32_t asInt = (int32_t)d;
                    if ((double)asInt == d && !(asInt == 0 && signbit(d))) {
                        svs[k] = ((uint32_t)asInt << 3) | CH_STAG_SMI;
                        goto tpl_val_done;
                    }
                }
                {
                    ChVmState *vmBox = p->vm;
                    uint32_t boxOff = vmBox->nurseryPtr;
                    if (__builtin_expect(boxOff + 16u > vmBox->nurseryEnd || boxOff + 16u < boxOff, 0)) goto miss;
                    vmBox->nurseryPtr = boxOff + 16u;
                    ChBoxedDoubleCell bd = { { CH_CELL_BOXED_DOUBLE, vmBox->allocFlags, 0u, 0u }, d };
                    memcpy(vmBox->cageBase + boxOff, &bd, sizeof(bd));
                    svs[k] = boxOff | CH_STAG_BOXED_DOUBLE;
                }
            tpl_val_done:;
            } else {
                goto miss;
            }
        } else if (vc == '"') {
            p->pos = pos;
            uint64_t val = CH_ETAG_UNDEFINED;
            if (!jp_parse_string_val(p, &val)) {
                return (p->status != CH_JSON_OK) ? -1 : 0;
            }
            if (__builtin_expect(p->cache->valStrEpoch != startEpoch, 0)) goto miss;
            s = p->src;
            pos = p->pos;
            svs[k] = ((uint32_t)val) | CH_STAG_STRING;
        } else if (vc == 't') {
            if (__builtin_expect(pos + 4u > n, 0)) goto miss;
            uint32_t w, wt;
            memcpy(&w, s + pos, 4u);
            memcpy(&wt, "true", 4u);
            if (__builtin_expect(w != wt, 0)) goto miss;
            pos += 4u;
            svs[k] = CH_SV_TRUE;
        } else if (vc == 'f') {
            if (__builtin_expect(pos + 5u > n, 0)) goto miss;
            uint32_t w, wf;
            memcpy(&w, s + pos, 4u);
            memcpy(&wf, "fals", 4u);
            if (__builtin_expect(w != wf || s[pos + 4u] != 'e', 0)) goto miss;
            pos += 5u;
            svs[k] = CH_SV_FALSE;
        } else if (vc == 'n') {
            if (__builtin_expect(pos + 4u > n, 0)) goto miss;
            uint32_t w, wn;
            memcpy(&w, s + pos, 4u);
            memcpy(&wn, "null", 4u);
            if (__builtin_expect(w != wn, 0)) goto miss;
            pos += 4u;
            svs[k] = CH_SV_NULL;
        } else if (vc == '[') {
            p->pos = pos;
            uint64_t val = CH_ETAG_UNDEFINED;
            if (!jp_parse_array(p, &val)) {
                return (p->status != CH_JSON_OK) ? -1 : 0;
            }
            nestedEnd = p->pos;
            if (__builtin_expect(p->cache->valStrEpoch != startEpoch, 0)) goto miss;
            s = p->src;
            pos = p->pos;
            svs[k] = ((uint32_t)val) | CH_STAG_OBJECT;
        } else if (vc == '{') {
            p->pos = pos;
            uint64_t val = CH_ETAG_UNDEFINED;
            if (!jp_parse_object(p, &val)) {
                return (p->status != CH_JSON_OK) ? -1 : 0;
            }
            nestedEnd = p->pos;
            if (__builtin_expect(p->cache->valStrEpoch != startEpoch, 0)) goto miss;
            s = p->src;
            pos = p->pos;
            svs[k] = ((uint32_t)val) | CH_STAG_OBJECT;
        } else {
            goto miss;
        }

        if (k + 1u < propCount) {
            if (__builtin_expect(pos >= n || s[pos] != ',', 0)) goto miss;
            pos++;
        } else {
            if (__builtin_expect(pos >= n || s[pos] != '}', 0)) goto miss;
            pos++;
        }
    }

    ChVmState *vm = p->vm;
    uint32_t objSz = tpl->objCellBytes;
    uint32_t objOff = vm->nurseryPtr;
    if (__builtin_expect(objOff + objSz > vm->nurseryEnd || objOff + objSz < objOff, 0)) goto miss;
    vm->nurseryPtr = objOff + objSz;

    ChObjectCell objCell;
    objCell.header.kind = CH_CELL_OBJECT;
    objCell.header.flags = vm->allocFlags;
    objCell.header.aux = tpl->inlineCap;
    objCell.header.extra = tpl->finalShapeId;
    objCell.overflow = 0u;
    objCell.proto = vm->objectProto;
    uint8_t *objRaw = vm->cageBase + objOff;
    memcpy(objRaw, &objCell, sizeof(objCell));
    uint32_t *slots = (uint32_t *)(objRaw + sizeof(ChObjectCell));
    memcpy(slots, svs, (size_t)propCount * 4u);
    for (uint32_t i = propCount; i < (uint32_t)tpl->inlineCap; i++) {
        slots[i] = CH_SV_EMPTY;
    }
    p->pos = pos;
    *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
    return 1;

miss:
    p->tplLost += nestedEnd - objContentPos;
    p->pos = objContentPos;
    return 0;
}

static int jp_parse_object(JsonParser *p, uint64_t *outVal) {
    if (++p->depth > CH_JSON_MAX_DEPTH) {
        jp_set_err(p, CH_JSON_ERR_DEPTH, "Maximum JSON nesting depth exceeded");
        return 0;
    }
    p->pos++; /* skip '{' */
    if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
        jp_skip_ws(p);
    }

    if (__builtin_expect(p->depth < CH_JSON_TPL_DEPTHS && !p->vm->gcStress, 1)) {
        for (uint32_t way = 0u; way < CH_JSON_TPL_WAYS && jp_templates_pay(p); way++) {
            const ChJsonObjTemplate *tpl = &p->cache->objTpl[p->depth][way];
            if (!tpl->valid) continue;
            int tr = jp_parse_object_template(p, tpl, p->pos, outVal);
            if (__builtin_expect(tr == 1, 1)) {
                p->depth--;
                return 1;
            }
            if (__builtin_expect(tr < 0, 0)) {
                p->depth--;
                return 0;
            }
        }
    }

    uint32_t base = p->rootCount;
    uint32_t shapeId = 0;
    uint32_t propCount = 0;
    uint8_t hasBoxedDouble = 0;
    uint8_t useLocalSvs = 1;
    uint8_t trainOk = (p->depth < CH_JSON_TPL_DEPTHS) ? 1u : 0u;
    uint32_t startEpoch = p->cache->valStrEpoch;
    uint32_t localSvs[32];
    ChJsonTplKey *trainKeys = trainOk ? p->cache->trainKeys[p->depth] : NULL;

    if (p->pos < p->len && p->src[p->pos] == '}') {
        p->pos++;
    } else {
        if (__builtin_expect(base + 32u > p->rootCap, 0)) {
            if (!jp_grow_roots(p, base + 32u)) {
                jp_set_err(p, CH_JSON_ERR_OOM, "Out of memory");
                p->depth--;
                return 0;
            }
        }
        for (;;) {
            if (__builtin_expect(p->pos >= p->len || p->src[p->pos] != '"', 0)) {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected property name string in object");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }

            /* Predicted next-key fast path (depth-separated so nested objects don't thrash shape 0) */
            ChJsonKeyPred *pred = &p->cache->nextPred[(shapeId ^ (p->depth * 67u)) & CH_JSON_PRED_MASK];
            uint32_t slot = 0;
            int predHit = 0;
            if (__builtin_expect(
                    pred->valid &&
                    pred->parentShapeId == shapeId &&
                    p->pos + (uint32_t)pred->rawLen <= p->len, 1)) {
                uint32_t rlen = (uint32_t)pred->rawLen;
                if (__builtin_expect(rlen <= 16u && p->pos + 16u <= p->len, 1)) {
                    uint64_t w0, w1;
                    memcpy(&w0, p->src + p->pos, 8u);
                    memcpy(&w1, p->src + p->pos + 8u, 8u);
                    predHit = ((((w0 ^ pred->rawLo) & pred->maskLo) | ((w1 ^ pred->rawHi) & pred->maskHi)) == 0ULL);
                } else {
                    predHit = ch_json_eq_small(p->src + p->pos, pred->rawBytes, rlen);
                }
            }
            if (__builtin_expect(predHit, 1)) {
                p->pos += (uint32_t)pred->rawLen;
                shapeId = pred->nextShapeId;
                slot = pred->slot;
                if (trainOk && (uint32_t)slot == propCount && propCount < CH_JSON_TPL_MAX_KEYS && pred->rawLen <= 16u) {
                    trainKeys[propCount].rawLo = pred->rawLo;
                    trainKeys[propCount].rawHi = pred->rawHi;
                    trainKeys[propCount].maskLo = pred->maskLo;
                    trainKeys[propCount].maskHi = pred->maskHi;
                    trainKeys[propCount].rawLen = (uint8_t)pred->rawLen;
                } else {
                    trainOk = 0;
                }
            } else {
                uint32_t keyQuotePos = p->pos;
                p->pos++; /* skip '"' */
                uint8_t isRaw = 0;
                uint32_t keyStart = 0;
                uint32_t keyLen = 0;
                uint8_t keyAscii = 1;
                if (!jp_scan_string(p, &isRaw, &keyStart, &keyLen, &keyAscii)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                const uint8_t *keyBytes = isRaw ? (p->src + keyStart) : p->scratch;
                uint32_t parentShape = shapeId;
                uint32_t nextShape = 0;
                if (!jp_lookup_transition(p, parentShape, keyBytes, keyLen, &nextShape, &slot)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                uint32_t afterQuotePos = p->pos;
                jp_skip_ws(p);
                if (p->pos >= p->len || p->src[p->pos] != ':') {
                    jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected ':' after property name");
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                p->pos++; /* skip ':' */

                /* Train next-key predictor when key is raw and immediately followed by ':'.
                 * Never for a dictionary shape (see CH_SHAPE_IS_DICT). */
                if (__builtin_expect(CH_SHAPE_IS_DICT(parentShape) || CH_SHAPE_IS_DICT(nextShape), 0)) {
                    trainOk = 0;
                } else if (isRaw && afterQuotePos + 1u == p->pos) {
                    uint32_t rawTotal = p->pos - keyQuotePos;
                    if (rawTotal <= CH_JSON_PRED_KEY_MAX) {
                        pred->parentShapeId = parentShape;
                        pred->nextShapeId = nextShape;
                        pred->slot = (uint16_t)slot;
                        pred->rawLen = (uint16_t)rawTotal;
                        memcpy(pred->rawBytes, p->src + keyQuotePos, rawTotal);
                        if (rawTotal <= 16u) {
                            uint64_t rLo = 0, rHi = 0;
                            if (rawTotal <= 8u) {
                                memcpy(&rLo, p->src + keyQuotePos, rawTotal);
                                pred->rawLo = rLo;
                                pred->rawHi = 0ULL;
                                pred->maskLo = (rawTotal == 8u) ? ~UINT64_C(0) : ((UINT64_C(1) << (rawTotal * 8u)) - 1u);
                                pred->maskHi = 0ULL;
                            } else {
                                uint32_t rem = rawTotal - 8u;
                                memcpy(&rLo, p->src + keyQuotePos, 8u);
                                memcpy(&rHi, p->src + keyQuotePos + 8u, rem);
                                pred->rawLo = rLo;
                                pred->rawHi = rHi;
                                pred->maskLo = ~UINT64_C(0);
                                pred->maskHi = (rem == 8u) ? ~UINT64_C(0) : ((UINT64_C(1) << (rem * 8u)) - 1u);
                            }
                        }
                        pred->valid = 1;
                        if (trainOk && (uint32_t)slot == propCount && propCount < CH_JSON_TPL_MAX_KEYS && rawTotal <= 16u) {
                            trainKeys[propCount].rawLo = pred->rawLo;
                            trainKeys[propCount].rawHi = pred->rawHi;
                            trainKeys[propCount].maskLo = pred->maskLo;
                            trainKeys[propCount].maskHi = pred->maskHi;
                            trainKeys[propCount].rawLen = (uint8_t)rawTotal;
                        } else {
                            trainOk = 0;
                        }
                    } else {
                        trainOk = 0;
                    }
                } else {
                    trainOk = 0;
                }
                shapeId = nextShape;
            }

            /* Ensure root slot exists before parsing value (handles duplicate keys cleanly) */
            if (__builtin_expect((uint32_t)slot == propCount && propCount < 32u, 1)) {
                p->roots[base + propCount] = CH_ETAG_EMPTY;
                localSvs[propCount] = CH_SV_EMPTY;
                propCount++;
                p->rootCount = base + propCount;
            } else {
                if (useLocalSvs && (uint32_t)slot >= 32u) {
                    jp_materialize_local_roots(p, base, propCount, localSvs);
                    useLocalSvs = 0;
                }
                while (propCount <= (uint32_t)slot) {
                    if (!jp_push_root(p, CH_ETAG_EMPTY, NULL)) {
                        jp_pop_roots(p, base);
                        p->depth--;
                        return 0;
                    }
                    if (useLocalSvs && propCount < 32u) localSvs[propCount] = CH_SV_EMPTY;
                    propCount++;
                }
            }

            /* Fast inline value parsing directly into SmallValue (avoids int<->double round-trips) */
            if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
                jp_skip_ws(p);
            }
            if (__builtin_expect(p->pos >= p->len, 0)) {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unexpected end of JSON input");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
            uint8_t vc = p->src[p->pos];
            if (useLocalSvs && (uint32_t)(vc - '0') <= 9u) {
                const uint8_t *s = p->src;
                uint32_t i = p->pos;
                uint32_t n = p->len;
                uint32_t intAcc = 0;
                uint32_t digits = 0;
                if (vc == '0') {
                    i++;
                    digits = 1;
                    if (__builtin_expect(i < n && (uint32_t)(s[i] - '0') <= 9u, 0)) {
                        goto slow_val_parse;
                    }
                } else {
                    while (i < n && (uint32_t)(s[i] - '0') <= 9u && digits < 8u) {
                        intAcc = intAcc * 10u + (uint32_t)(s[i] - '0');
                        digits++;
                        i++;
                    }
                }
                if (__builtin_expect(i < n && (s[i] == ',' || s[i] == '}'), 1)) {
                    p->pos = i;
                    localSvs[slot] = (intAcc << 3) | CH_STAG_SMI;
                    p->roots[base + slot] = CH_ETAG_EMPTY;
                    goto after_val_parse;
                }
                goto slow_val_parse;
            }
            if (useLocalSvs && vc == '"') {
                uint64_t val = CH_ETAG_UNDEFINED;
                if (!jp_parse_string_val(p, &val)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                localSvs[slot] = ((uint32_t)val) | CH_STAG_STRING;
                p->roots[base + slot] = val;
                goto after_val_parse;
            }
            if (useLocalSvs && vc == 't' && p->pos + 4u <= p->len) {
                uint32_t w;
                memcpy(&w, p->src + p->pos, 4u);
                uint32_t wTrue;
                memcpy(&wTrue, "true", 4u);
                if (__builtin_expect(w == wTrue, 1)) {
                    p->pos += 4u;
                    localSvs[slot] = CH_SV_TRUE;
                    p->roots[base + slot] = CH_ETAG_EMPTY;
                    goto after_val_parse;
                }
                goto slow_val_parse;
            }
            if (useLocalSvs && vc == 'f' && p->pos + 5u <= p->len) {
                uint32_t w;
                memcpy(&w, p->src + p->pos, 4u);
                uint32_t wFals;
                memcpy(&wFals, "fals", 4u);
                if (__builtin_expect(w == wFals && p->src[p->pos + 4u] == 'e', 1)) {
                    p->pos += 5u;
                    localSvs[slot] = CH_SV_FALSE;
                    p->roots[base + slot] = CH_ETAG_EMPTY;
                    goto after_val_parse;
                }
                goto slow_val_parse;
            }
            if (useLocalSvs && vc == 'n' && p->pos + 4u <= p->len) {
                uint32_t w;
                memcpy(&w, p->src + p->pos, 4u);
                uint32_t wNull;
                memcpy(&wNull, "null", 4u);
                if (__builtin_expect(w == wNull, 1)) {
                    p->pos += 4u;
                    localSvs[slot] = CH_SV_NULL;
                    p->roots[base + slot] = CH_ETAG_EMPTY;
                    goto after_val_parse;
                }
                goto slow_val_parse;
            }

        slow_val_parse: {
                uint64_t val = CH_ETAG_UNDEFINED;
                if (!jp_parse_value(p, &val)) {
                    jp_pop_roots(p, base);
                    p->depth--;
                    return 0;
                }
                if (jp_needs_box_double(val)) {
                    if (useLocalSvs) {
                        jp_materialize_local_roots(p, base, propCount, localSvs);
                        useLocalSvs = 0;
                    }
                    hasBoxedDouble = 1;
                } else if (useLocalSvs) {
                    localSvs[slot] = jp_pack_sv_noalloc(val);
                }
                p->roots[base + slot] = val;
            }

        after_val_parse:
            if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
                jp_skip_ws(p);
            }
            if (__builtin_expect(p->pos >= p->len, 0)) {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unterminated object");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
            uint8_t c = p->src[p->pos];
            if (c == ',') {
                p->pos++;
                if (__builtin_expect(p->pos < p->len && p->src[p->pos] <= ' ', 0)) {
                    jp_skip_ws(p);
                }
            } else if (c == '}') {
                p->pos++;
                break;
            } else {
                jp_set_err(p, CH_JSON_ERR_SYNTAX, "Expected ',' or '}' in object");
                jp_pop_roots(p, base);
                p->depth--;
                return 0;
            }
        }
    }

    ChVmState *vm = p->vm;
    uint16_t inlineCap = propCount == 0u ? 4u : (propCount <= CH_JSON_OBJ_INLINE_MAX ? (uint16_t)propCount : (uint16_t)CH_JSON_OBJ_INLINE_MAX);
    if (trainOk && propCount >= 1u && propCount <= CH_JSON_TPL_MAX_KEYS && p->depth < CH_JSON_TPL_DEPTHS) {
        uint32_t way = 0u;
        ChJsonObjTemplate *ways = p->cache->objTpl[p->depth];
        if (ways[0].valid && ways[0].finalShapeId == shapeId) {
            way = 0u;
        } else if (ways[1].valid && ways[1].finalShapeId == shapeId) {
            way = 1u;
        } else if (!ways[0].valid) {
            way = 0u;
        } else if (!ways[1].valid) {
            way = 1u;
        } else {
            way = p->cache->objTplVictim[p->depth] & 1u;
            p->cache->objTplVictim[p->depth] = (uint8_t)(way ^ 1u);
        }
        ChJsonObjTemplate *tpl = &ways[way];
        tpl->finalShapeId = shapeId;
        tpl->propCount = (uint16_t)propCount;
        tpl->inlineCap = inlineCap;
        tpl->objCellBytes = ch_json_align8((uint32_t)sizeof(ChObjectCell) + (uint32_t)inlineCap * 4u);
        memcpy(tpl->keys, trainKeys, (size_t)propCount * sizeof(ChJsonTplKey));
        tpl->valid = 1u;
    }
    uint8_t objOld = 0;
    uint32_t objOff = jp_alloc(p, (uint32_t)sizeof(ChObjectCell) + (uint32_t)inlineCap * 4u, &objOld);
    if (!objOff) { jp_pop_roots(p, base); p->depth--; return 0; }

    ChObjectCell objCell;
    objCell.header.kind = CH_CELL_OBJECT;
    objCell.header.flags = objOld ? CH_FLAG_OLD_GEN : 0u;
    objCell.header.aux = inlineCap;
    objCell.header.extra = shapeId;
    objCell.overflow = 0;
    objCell.proto = vm->objectProto;
    uint8_t *objRaw = vm->cageBase + objOff;
    memcpy(objRaw, &objCell, sizeof(objCell));

    /* Ultra-fast zero-repack path when all slots fit in localSvs and no GC occurred */
    if (__builtin_expect(useLocalSvs && !hasBoxedDouble, 1)) {
        uint32_t *slots = (uint32_t *)(objRaw + sizeof(ChObjectCell));
        if (__builtin_expect(p->cache->valStrEpoch == startEpoch && !objOld, 1)) {
            if (propCount > 0) {
                memcpy(slots, localSvs, (size_t)propCount * 4u);
            }
            for (uint32_t i = propCount; i < (uint32_t)inlineCap; i++) {
                slots[i] = CH_SV_EMPTY;
            }
        } else {
            if (objOld && vm->objectProto) ch_check_write_barrier(vm, objOff, vm->objectProto | CH_STAG_OBJECT);
            const uint64_t *vals = p->roots + base;
            for (uint32_t i = 0; i < propCount; i++) {
                uint32_t sv = (vals[i] != CH_ETAG_EMPTY) ? jp_pack_sv_noalloc(vals[i]) : localSvs[i];
                slots[i] = sv;
                if (objOld) ch_check_write_barrier(vm, objOff, sv);
            }
            for (uint32_t i = propCount; i < (uint32_t)inlineCap; i++) {
                slots[i] = CH_SV_EMPTY;
            }
        }
        jp_pop_roots(p, base);
        p->depth--;
        *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
        return 1;
    }

    /* Fast GC-free path for >32 inline properties with no boxed doubles */
    if (__builtin_expect(propCount <= (uint32_t)inlineCap && !hasBoxedDouble, 1)) {
        uint32_t *slots = (uint32_t *)(objRaw + sizeof(ChObjectCell));
        const uint64_t *vals = p->roots + base;
        if (__builtin_expect(!objOld, 1)) {
            for (uint32_t i = 0; i < propCount; i++) {
                slots[i] = jp_pack_sv_noalloc(vals[i]);
            }
            for (uint32_t i = propCount; i < (uint32_t)inlineCap; i++) {
                slots[i] = CH_SV_EMPTY;
            }
        } else {
            if (vm->objectProto) ch_check_write_barrier(vm, objOff, vm->objectProto | CH_STAG_OBJECT);
            for (uint32_t i = 0; i < propCount; i++) {
                uint32_t sv = jp_pack_sv_noalloc(vals[i]);
                slots[i] = sv;
                ch_check_write_barrier(vm, objOff, sv);
            }
            for (uint32_t i = propCount; i < (uint32_t)inlineCap; i++) {
                slots[i] = CH_SV_EMPTY;
            }
        }
        jp_pop_roots(p, base);
        p->depth--;
        *outVal = CH_PTAG_OBJECT | (uint64_t)objOff;
        return 1;
    }

    /* General path: boxed doubles or >256 overflow properties (GC-safe across every slot) */
    uint32_t emptySv = CH_SV_EMPTY;
    for (uint32_t i = 0; i < (uint32_t)inlineCap; i++) {
        memcpy(objRaw + sizeof(ChObjectCell) + i * 4u, &emptySv, sizeof(emptySv));
    }
    if (objOld && vm->objectProto) {
        ch_check_write_barrier(vm, objOff, vm->objectProto | CH_STAG_OBJECT);
    }

    uint32_t objRootIdx = 0;
    if (!jp_push_root(p, CH_PTAG_OBJECT | (uint64_t)objOff, &objRootIdx)) {
        jp_pop_roots(p, base); p->depth--; return 0;
    }

    uint32_t ovfRootIdx = 0;
    uint32_t inlineCount = propCount < (uint32_t)inlineCap ? propCount : (uint32_t)inlineCap;
    for (uint32_t i = 0; i < inlineCount; i++) {
        uint32_t sv = CH_SV_EMPTY;
        if (!jp_pack_sv(p, p->roots[base + i], &sv)) {
            jp_pop_roots(p, base); p->depth--; return 0;
        }
        objOff = (uint32_t)p->roots[objRootIdx];
        memcpy(vm->cageBase + objOff + sizeof(ChObjectCell) + i * 4u, &sv, sizeof(sv));
        ch_check_write_barrier(vm, objOff, sv);
    }

    if (__builtin_expect(propCount > (uint32_t)inlineCap, 0)) {
        uint32_t ovfCount = propCount - (uint32_t)inlineCap;
        uint8_t ovfOld = 0;
        uint32_t ovfOff = jp_alloc(p, (uint32_t)sizeof(ChSmallValueArrayCell) + ovfCount * 4u, &ovfOld);
        if (!ovfOff) { jp_pop_roots(p, base); p->depth--; return 0; }
        ChSmallValueArrayCell ovfHdr = { { CH_CELL_SV_ARRAY, ovfOld ? CH_FLAG_OLD_GEN : 0u, 0, ovfCount }, 0, 0 };
        memcpy(vm->cageBase + ovfOff, &ovfHdr, sizeof(ovfHdr));
        if (!jp_push_root(p, CH_PTAG_OBJECT | (uint64_t)ovfOff, &ovfRootIdx)) {
            jp_pop_roots(p, base); p->depth--; return 0;
        }
        objOff = (uint32_t)p->roots[objRootIdx];
        memcpy(vm->cageBase + objOff + offsetof(ChObjectCell, overflow), &ovfOff, sizeof(ovfOff));
        ch_check_write_barrier(vm, objOff, ovfOff | CH_STAG_OBJECT);

        for (uint32_t i = 0; i < ovfCount; i++) {
            uint32_t sv = CH_SV_EMPTY;
            if (!jp_pack_sv(p, p->roots[base + (uint32_t)inlineCap + i], &sv)) {
                jp_pop_roots(p, base); p->depth--; return 0;
            }
            ovfOff = (uint32_t)p->roots[ovfRootIdx];
            uint8_t *ovfRaw = vm->cageBase + ovfOff;
            memcpy(ovfRaw + sizeof(ChSmallValueArrayCell) + i * 4u, &sv, sizeof(sv));
            uint32_t newLen = i + 1u;
            memcpy(ovfRaw + offsetof(ChSmallValueArrayCell, len), &newLen, sizeof(newLen));
            ch_check_write_barrier(vm, ovfOff, sv);
        }
    }

    uint64_t result = p->roots[objRootIdx];
    jp_pop_roots(p, base);
    p->depth--;
    *outVal = result;
    return 1;
}

static inline int jp_parse_value(JsonParser *p, uint64_t *outVal) {
    jp_skip_ws(p);
    if (__builtin_expect(p->pos >= p->len, 0)) {
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unexpected end of JSON input");
        return 0;
    }
    uint8_t c = p->src[p->pos];
    if (c == '"') return jp_parse_string_val(p, outVal);
    if ((uint32_t)(c - '0') <= 9u || c == '-') return jp_parse_number(p, outVal);
    if (c == '{') return jp_parse_object(p, outVal);
    if (c == '[') return jp_parse_array(p, outVal);
    if (c == 't') {
        if (p->pos + 4u <= p->len && memcmp(p->src + p->pos, "true", 4) == 0) {
            p->pos += 4u;
            *outVal = CH_ETAG_TRUE;
            return 1;
        }
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid token");
        return 0;
    }
    if (c == 'f') {
        if (p->pos + 5u <= p->len && memcmp(p->src + p->pos, "false", 5) == 0) {
            p->pos += 5u;
            *outVal = CH_ETAG_FALSE;
            return 1;
        }
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid token");
        return 0;
    }
    if (c == 'n') {
        if (p->pos + 4u <= p->len && memcmp(p->src + p->pos, "null", 4) == 0) {
            p->pos += 4u;
            *outVal = CH_ETAG_NULL;
            return 1;
        }
        jp_set_err(p, CH_JSON_ERR_SYNTAX, "Invalid token");
        return 0;
    }
    jp_set_err(p, CH_JSON_ERR_SYNTAX, "Unexpected token in JSON");
    return 0;
}

int32_t ch_json_parse(
    ChVmState *vm,
    uint64_t inputStrVal,
    const ChJsonHostOps *host,
    uint64_t *outVal,
    char *errBuf,
    uint32_t errBufLen
) {
    ChJsonCache *cache = ch_json_get_cache(vm);
    if (!cache) return CH_JSON_ERR_OOM;
    ChJsonParseCache *parseCache = ch_json_get_parse_cache(cache);
    if (!parseCache) return CH_JSON_ERR_OOM;
    jp_bump_valstr_epoch(parseCache);

    JsonParser p;
    p.vm = vm;
    p.host = host;
    p.cache = parseCache;
    p.src = NULL;
    p.len = 0;
    p.pos = 0;
    p.depth = 0;
    p.dictShapes = 0;
    p.tplLost = 0u;
    uint8_t borrowedCacheRoots = 0;
    if (!cache->rootsInUse) {
        cache->rootsInUse = 1;
        borrowedCacheRoots = 1;
        if (cache->parseRoots && cache->parseRootsCap > 512u) {
            p.roots = cache->parseRoots;
            p.rootCap = cache->parseRootsCap;
        } else {
            p.roots = p.inlineRoots;
            p.rootCap = 512u;
        }
    } else {
        p.roots = p.inlineRoots;
        p.rootCap = 512u;
    }
    p.rootCount = 1;
    p.roots[0] = inputStrVal;
    p.scratch = p.inlineScratch;
    p.scratchCap = sizeof(p.inlineScratch);
    p.errBuf = errBuf;
    p.errBufLen = errBufLen;
    p.status = CH_JSON_OK;

    uint64_t *savedRoots = vm->cTempRoots;
    uint32_t savedRootCount = vm->cTempRootCount;
    vm->cTempRoots = p.roots;
    vm->cTempRootCount = p.rootCount;

    jp_refresh_src(&p);
    if (!p.src && p.len > 0) {
        jp_set_err(&p, CH_JSON_ERR_SYNTAX, "Invalid JSON input string");
    } else {
        uint64_t val = CH_ETAG_UNDEFINED;
        if (jp_parse_value(&p, &val)) {
            jp_skip_ws(&p);
            if (p.pos != p.len) {
                jp_set_err(&p, CH_JSON_ERR_SYNTAX, "Unexpected trailing characters in JSON");
            } else {
                *outVal = val;
            }
        }
    }

    vm->cTempRoots = savedRoots;
    vm->cTempRootCount = savedRootCount;
    if (borrowedCacheRoots) {
        if (p.roots != p.inlineRoots) {
            if (p.rootCap <= 65536u) {
                cache->parseRoots = p.roots;
                cache->parseRootsCap = p.rootCap;
            } else {
                free(p.roots);
                cache->parseRoots = NULL;
                cache->parseRootsCap = 0;
            }
        }
        cache->rootsInUse = 0;
    } else if (p.roots != p.inlineRoots) {
        free(p.roots);
    }
    if (p.scratch != p.inlineScratch) free(p.scratch);
    /* All the objects of the result have their shapes in their headers now. */
    if (__builtin_expect(p.dictShapes != 0u, 0)) host->releaseShapes(vm, p.dictShapes);
    return p.status;
}

/* =========================================================================
 * Fast JSON.stringify Implementation
 * ========================================================================= */

static const char CH_DIGITS2[201] =
    "00010203040506070809"
    "10111213141516171819"
    "20212223242526272829"
    "30313233343536373839"
    "40414243444546474849"
    "50515253545556575859"
    "60616263646566676869"
    "70717273747576777879"
    "80818283848586878889"
    "90919293949596979899";

static const char CH_HEX_LOWER[17] = "0123456789abcdef";

typedef struct {
    ChVmState *vm;
    const ChJsonHostOps *host;
    ChJsonCache *cache;

    uint8_t *buf;
    size_t len;
    size_t cap;
    uint8_t isAscii;

    const uint8_t *space;
    uint32_t spaceLen;
    uint32_t depth;

    /* The number of host calls that can run script code or a GC. After such a call, a writer
     * reads its object again. */
    uint32_t hostCalls;
    /* Prototypes (cage offsets) without `toJSON` in their chain. A host call empties the table. */
    uint32_t cleanProtos[CH_JSON_CLEAN_PROTOS];
    /* The last ones for an object and for an array, or 0: without a prototype there is no `toJSON`. */
    uint32_t lastCleanProto;
    uint32_t lastCleanArrayProto;

    uintptr_t stackLimit; /* the lowest address for the native stack of a writer, or 0 before the first check */
    /* Cycle detection & GC-rooted stack (stores tagged object values so GC updates offsets). All entries are
     * different. js_write_compact adds its objects only when it needs them here (js_sync_stack). */
    uint64_t *stack;
    uint32_t stackCount;
    uint32_t stackCap;
    uint64_t inlineStack[64];

    char *errBuf;
    uint32_t errBufLen;
    int32_t status;

    uint8_t inlineBuf[16384]; /* the last field, so that the offsets of the other fields are small */
} JsonStringifier;

static void js_set_err(JsonStringifier *s, int32_t code, const char *msg) {
    if (s->status == CH_JSON_OK) {
        s->status = code;
        if (s->errBuf && s->errBufLen > 0) {
            snprintf(s->errBuf, s->errBufLen, "%s", msg);
        }
    }
}

static int js_buf_grow(JsonStringifier *s, size_t need) {
    size_t newCap = s->cap * 2u;
    while (newCap < need) {
        if (newCap > (size_t)1u << 30) {
            js_set_err(s, CH_JSON_ERR_OOM, "Stringify output too large");
            return 0;
        }
        newCap *= 2u;
    }
    uint8_t *next;
    if (s->buf == s->inlineBuf) {
        next = (uint8_t *)malloc(newCap);
        if (!next) { js_set_err(s, CH_JSON_ERR_OOM, "Out of memory"); return 0; }
        memcpy(next, s->inlineBuf, s->len);
    } else {
        next = (uint8_t *)realloc(s->buf, newCap);
        if (!next) { js_set_err(s, CH_JSON_ERR_OOM, "Out of memory"); return 0; }
    }
    s->buf = next;
    s->cap = newCap;
    return 1;
}

static inline int js_reserve(JsonStringifier *s, size_t extra) {
    if (__builtin_expect(s->len + extra <= s->cap, 1)) return 1;
    return js_buf_grow(s, s->len + extra);
}

static inline void js_putc_unchecked(JsonStringifier *s, uint8_t c) {
    s->buf[s->len++] = c;
}

static inline int js_putc(JsonStringifier *s, uint8_t c) {
    if (!js_reserve(s, 1u)) return 0;
    s->buf[s->len++] = c;
    return 1;
}

static inline int js_puts(JsonStringifier *s, const void *src, size_t n) {
    if (!js_reserve(s, n)) return 0;
    memcpy(s->buf + s->len, src, n);
    s->len += n;
    return 1;
}

static int js_write_indent(JsonStringifier *s, uint32_t level) {
    if (s->spaceLen == 0) return 1;
    size_t total = 1u + (size_t)level * (size_t)s->spaceLen;
    if (!js_reserve(s, total)) return 0;
    uint8_t *dst = s->buf + s->len;
    *dst++ = '\n';
    for (uint32_t i = 0; i < level; i++) {
        memcpy(dst, s->space, s->spaceLen);
        dst += s->spaceLen;
    }
    s->len += total;
    return 1;
}

static inline int js_write_u64(JsonStringifier *s, uint64_t v) {
    if (!js_reserve(s, 24u)) return 0;
    if (v < 10u) {
        s->buf[s->len++] = (uint8_t)('0' + v);
        return 1;
    }
    if (v < 100u) {
        uint32_t idx = (uint32_t)v * 2u;
        s->buf[s->len++] = (uint8_t)CH_DIGITS2[idx];
        s->buf[s->len++] = (uint8_t)CH_DIGITS2[idx + 1u];
        return 1;
    }
    if (v < 10000u) {
        uint32_t q = (uint32_t)(v / 100u);
        uint32_t r = (uint32_t)(v % 100u);
        if (q >= 10u) {
            s->buf[s->len++] = (uint8_t)CH_DIGITS2[q * 2u];
            s->buf[s->len++] = (uint8_t)CH_DIGITS2[q * 2u + 1u];
        } else {
            s->buf[s->len++] = (uint8_t)('0' + q);
        }
        s->buf[s->len++] = (uint8_t)CH_DIGITS2[r * 2u];
        s->buf[s->len++] = (uint8_t)CH_DIGITS2[r * 2u + 1u];
        return 1;
    }
    char tmp[24];
    char *end = tmp + sizeof(tmp);
    char *p = end;
    while (v >= 100u) {
        uint32_t r = (uint32_t)(v % 100u) * 2u;
        v /= 100u;
        *--p = CH_DIGITS2[r + 1u];
        *--p = CH_DIGITS2[r];
    }
    if (v >= 10u) {
        uint32_t r = (uint32_t)v * 2u;
        *--p = CH_DIGITS2[r + 1u];
        *--p = CH_DIGITS2[r];
    } else {
        *--p = (char)('0' + v);
    }
    size_t n = (size_t)(end - p);
    memcpy(s->buf + s->len, p, n);
    s->len += n;
    return 1;
}

static inline int js_write_i64(JsonStringifier *s, int64_t v) {
    if (v < 0) {
        if (!js_putc(s, '-')) return 0;
        return js_write_u64(s, (uint64_t)(-(v + 1)) + 1u);
    }
    return js_write_u64(s, (uint64_t)v);
}

/* Writes a number with 5 to 20 digits. */
static __attribute__((noinline)) uint8_t *js_emit_long_u64(uint8_t *dst, uint64_t v) {
    uint32_t digits = 5u;
    for (uint64_t limit = 100000u; digits < 20u && v >= limit; limit *= 10u) digits++;
    uint8_t *const end = dst + digits;
    uint8_t *p = end;
    while (v >= 100u) {
        const uint32_t r = (uint32_t)(v % 100u) * 2u;
        v /= 100u;
        *--p = (uint8_t)CH_DIGITS2[r + 1u];
        *--p = (uint8_t)CH_DIGITS2[r];
    }
    if (v >= 10u) {
        *--p = (uint8_t)CH_DIGITS2[v * 2u + 1u];
        *--p = (uint8_t)CH_DIGITS2[v * 2u];
    } else {
        *--p = (uint8_t)('0' + v);
    }
    return end;
}

static inline uint8_t *js_emit_u64_unchecked(uint8_t *dst, uint64_t v) {
    if (v < 10u) {
        *dst++ = (uint8_t)('0' + v);
        return dst;
    }
    if (v < 100u) {
        uint32_t idx = (uint32_t)v * 2u;
        dst[0] = (uint8_t)CH_DIGITS2[idx];
        dst[1] = (uint8_t)CH_DIGITS2[idx + 1u];
        return dst + 2u;
    }
    if (v < 10000u) {
        uint32_t q = (uint32_t)(v / 100u);
        uint32_t r = (uint32_t)(v % 100u);
        if (q >= 10u) {
            dst[0] = (uint8_t)CH_DIGITS2[q * 2u];
            dst[1] = (uint8_t)CH_DIGITS2[q * 2u + 1u];
            dst += 2u;
        } else {
            *dst++ = (uint8_t)('0' + q);
        }
        dst[0] = (uint8_t)CH_DIGITS2[r * 2u];
        dst[1] = (uint8_t)CH_DIGITS2[r * 2u + 1u];
        return dst + 2u;
    }
    return js_emit_long_u64(dst, v);
}

static inline uint8_t *js_emit_i64_unchecked(uint8_t *dst, int64_t v) {
    if (v < 0) {
        *dst++ = '-';
        return js_emit_u64_unchecked(dst, (uint64_t)(-(v + 1)) + 1u);
    }
    return js_emit_u64_unchecked(dst, (uint64_t)v);
}

static inline uint8_t *js_emit_double_unchecked(uint8_t *dst, double d) {
    if (__builtin_expect(!isfinite(d), 0)) {
        memcpy(dst, "null", 4u);
        return dst + 4u;
    }
    if (d == 0.0) {
        *dst++ = '0';
        return dst;
    }
    if (d >= -9007199254740991.0 && d <= 9007199254740991.0) {
        int64_t iv = (int64_t)d;
        if ((double)iv == d) {
            return js_emit_i64_unchecked(dst, iv);
        }
    }
    return dst + ch_dtoa_ecma(d, dst);
}

/* Format any IEEE-754 double according to ECMA-262 Number::toString into `out` (at least 36 bytes). */
uint32_t chamois_ecma_number_to_ascii(double d, uint8_t *out) {
    if (__builtin_expect(!isfinite(d), 0)) {
        if (isnan(d)) {
            memcpy(out, "NaN", 3u);
            return 3u;
        }
        if (signbit(d)) {
            memcpy(out, "-Infinity", 9u);
            return 9u;
        }
        memcpy(out, "Infinity", 8u);
        return 8u;
    }
    if (d == 0.0) {
        out[0] = '0';
        return 1u;
    }
    if (d >= -9007199254740991.0 && d <= 9007199254740991.0) {
        int64_t iv = (int64_t)d;
        if ((double)iv == d) {
            return (uint32_t)(js_emit_i64_unchecked(out, iv) - out);
        }
    }
    return ch_dtoa_ecma(d, out);
}

static inline int js_write_double(JsonStringifier *s, double d) {
    if (!js_reserve(s, 36u)) return 0;
    uint8_t *start = s->buf + s->len;
    uint8_t *end = js_emit_double_unchecked(start, d);
    s->len += (size_t)(end - start);
    return 1;
}

static inline uint8_t *js_emit_escape_unchecked(uint8_t *dst, uint8_t c) {
    switch (c) {
        case '"':  dst[0] = '\\'; dst[1] = '"';  return dst + 2u;
        case '\\': dst[0] = '\\'; dst[1] = '\\'; return dst + 2u;
        case '\b': dst[0] = '\\'; dst[1] = 'b';  return dst + 2u;
        case '\f': dst[0] = '\\'; dst[1] = 'f';  return dst + 2u;
        case '\n': dst[0] = '\\'; dst[1] = 'n';  return dst + 2u;
        case '\r': dst[0] = '\\'; dst[1] = 'r';  return dst + 2u;
        case '\t': dst[0] = '\\'; dst[1] = 't';  return dst + 2u;
        default:
            dst[0] = '\\';
            dst[1] = 'u';
            dst[2] = '0';
            dst[3] = '0';
            dst[4] = (uint8_t)CH_HEX_LOWER[(c >> 4) & 0xFu];
            dst[5] = (uint8_t)CH_HEX_LOWER[c & 0xFu];
            return dst + 6u;
    }
}

static __attribute__((noinline)) int js_write_quoted_escaped(
    JsonStringifier *s,
    const uint8_t *bytes,
    uint32_t len,
    uint32_t i
) {
    /* Already wrote opening '"' and clean prefix bytes[0..i); bytes[i] is the first escape char. */
    if (__builtin_expect(len - i > 65536u, 0)) {
        while (i < len) {
            if (!js_reserve(s, 24u)) return 0;
#if CH_JSON_NEON
            const uint8x16_t vQuote = vdupq_n_u8('"');
            const uint8x16_t vSlash = vdupq_n_u8('\\');
            const uint8x16_t vCtrl  = vdupq_n_u8(0x20u);
            if (i + 16u <= len) {
                uint8x16_t chunk = vld1q_u8(bytes + i);
                uint8x16_t special = vorrq_u8(
                    vorrq_u8(vceqq_u8(chunk, vQuote), vceqq_u8(chunk, vSlash)),
                    vcltq_u8(chunk, vCtrl)
                );
                vst1q_u8(s->buf + s->len, chunk);
                uint8x8_t narrow = vshrn_n_u16(vreinterpretq_u16_u8(special), 4);
                uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrow), 0);
                if (mask == 0) {
                    s->len += 16u;
                    i += 16u;
                    continue;
                }
                uint32_t off = (uint32_t)(__builtin_ctzll(mask) >> 2);
                s->len += off;
                i += off;
            }
#endif
            uint8_t c = bytes[i++];
            if (c == '"' || c == '\\' || c < 0x20u) {
                uint8_t *end = js_emit_escape_unchecked(s->buf + s->len, c);
                s->len = (size_t)(end - s->buf);
            } else {
                s->buf[s->len++] = c;
            }
        }
        return js_putc(s, '"');
    }

    /* Upfront worst-case reserve for remainder: zero bounds checks inside continuous NEON loop! */
    if (!js_reserve(s, (size_t)(len - i) * 6u + 18u)) return 0;
    uint8_t * __restrict dst = s->buf + s->len;
    dst = js_emit_escape_unchecked(dst, bytes[i++]);

#if CH_JSON_NEON
    const uint8x16_t vQuote = vdupq_n_u8('"');
    const uint8x16_t vSlash = vdupq_n_u8('\\');
    const uint8x16_t vCtrl  = vdupq_n_u8(0x20u);
    while (i + 16u <= len) {
        uint8x16_t chunk = vld1q_u8(bytes + i);
        uint8x16_t special = vorrq_u8(
            vorrq_u8(vceqq_u8(chunk, vQuote), vceqq_u8(chunk, vSlash)),
            vcltq_u8(chunk, vCtrl)
        );
        vst1q_u8(dst, chunk);
        uint8x8_t narrow = vshrn_n_u16(vreinterpretq_u16_u8(special), 4);
        uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrow), 0);
        if (__builtin_expect(mask == 0, 1)) {
            dst += 16u;
            i += 16u;
            continue;
        }
        uint32_t off = (uint32_t)(__builtin_ctzll(mask) >> 2);
        dst += off;
        i += off;
        dst = js_emit_escape_unchecked(dst, bytes[i++]);
    }
#endif

    while (i < len) {
        uint8_t c = bytes[i++];
        if (__builtin_expect(c == '"' || c == '\\' || c < 0x20u, 0)) {
            dst = js_emit_escape_unchecked(dst, c);
        } else {
            *dst++ = c;
        }
    }
    *dst++ = '"';
    s->len = (size_t)(dst - s->buf);
    return 1;
}

static int js_write_quoted_wtf8(JsonStringifier *s, const uint8_t *bytes, uint32_t len) {
    if (!js_reserve(s, (size_t)len * 6u + 4u)) return 0;
    uint8_t * __restrict dst = s->buf + s->len;
    *dst++ = '"';
    uint32_t i = 0;
    static const uint8_t hex[] = "0123456789abcdef";
    while (i < len) {
        uint8_t c = bytes[i];
        if (c == '"' || c == '\\' || c < 0x20u) {
            dst = js_emit_escape_unchecked(dst, c);
            i++;
        } else if (c == 0xEDu && i + 2u < len &&
                   (bytes[i + 1u] >= 0xA0u && bytes[i + 1u] <= 0xBFu) &&
                   (bytes[i + 2u] >= 0x80u && bytes[i + 2u] <= 0xBFu)) {
            uint32_t cp = ((uint32_t)(c & 0x0Fu) << 12u)
                        | ((uint32_t)(bytes[i + 1u] & 0x3Fu) << 6u)
                        | (uint32_t)(bytes[i + 2u] & 0x3Fu);
            *dst++ = '\\';
            *dst++ = 'u';
            *dst++ = hex[(cp >> 12u) & 0xFu];
            *dst++ = hex[(cp >> 8u) & 0xFu];
            *dst++ = hex[(cp >> 4u) & 0xFu];
            *dst++ = hex[cp & 0xFu];
            i += 3u;
        } else {
            *dst++ = c;
            i++;
        }
    }
    *dst++ = '"';
    s->len = (size_t)(dst - s->buf);
    return 1;
}

static int js_write_quoted_bytes(JsonStringifier *s, const uint8_t *bytes, uint32_t len, uint8_t bytesAscii) {
    if (!bytesAscii) {
        s->isAscii = 0;
        for (uint32_t k = 0; k + 2u < len; k++) {
            if (bytes[k] == 0xEDu && bytes[k + 1u] >= 0xA0u && bytes[k + 1u] <= 0xBFu) {
                return js_write_quoted_wtf8(s, bytes, len);
            }
        }
    }
    if (!js_reserve(s, (size_t)len + 2u)) return 0;

    uint8_t * __restrict dst = s->buf + s->len;
    *dst++ = '"';
    uint32_t i = 0;

#if CH_JSON_NEON
    if (len >= 16u) {
        const uint8x16_t vQuote = vdupq_n_u8('"');
        const uint8x16_t vSlash = vdupq_n_u8('\\');
        const uint8x16_t vCtrl  = vdupq_n_u8(0x20u);
        while (i + 16u <= len) {
            uint8x16_t chunk = vld1q_u8(bytes + i);
            uint8x16_t special = vorrq_u8(
                vorrq_u8(vceqq_u8(chunk, vQuote), vceqq_u8(chunk, vSlash)),
                vcltq_u8(chunk, vCtrl)
            );
            vst1q_u8(dst + i, chunk);
            uint8x8_t narrow = vshrn_n_u16(vreinterpretq_u16_u8(special), 4);
            uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrow), 0);
            if (__builtin_expect(mask != 0, 0)) {
                uint32_t off = (uint32_t)(__builtin_ctzll(mask) >> 2);
                i += off;
                s->len += 1u + (size_t)i;
                return js_write_quoted_escaped(s, bytes, len, i);
            }
            i += 16u;
        }
    }
#endif

    while (i < len) {
        uint8_t c = bytes[i];
        if (__builtin_expect(c == '"' || c == '\\' || c < 0x20u, 0)) {
            s->len += 1u + (size_t)i;
            return js_write_quoted_escaped(s, bytes, len, i);
        }
        dst[i] = c;
        i++;
    }

    dst[len] = '"';
    s->len += (size_t)len + 2u;
    return 1;
}

/* Build pre-quoted JSON key "\"<escaped>\":" once per shape property */
static void ch_json_add_shape_prop(void *ctx, const uint8_t *keyBytes, uint32_t keyLen, uint32_t atomId, uint32_t slot) {
    ChJsonShapeDesc *desc = (ChJsonShapeDesc *)ctx;
    if (desc->propCount >= desc->propCap) {
        uint32_t newCap = desc->propCap == 0 ? 8u : desc->propCap * 2u;
        ChJsonPropDesc *next = (ChJsonPropDesc *)realloc(desc->props, (size_t)newCap * sizeof(ChJsonPropDesc));
        if (!next) return;
        desc->props = next;
        desc->propCap = newCap;
    }

    /* Worst-case escaped key size: 2 quotes + 6 * keyLen + 1 colon + 16B tail pad for fast SIMD copy */
    size_t maxLen = (size_t)keyLen * 6u + 20u;
    uint8_t *qbuf = (uint8_t *)calloc(1, maxLen);
    if (!qbuf) return;
    uint32_t qi = 0;
    uint8_t isAscii = 1;
    qbuf[qi++] = '"';
    for (uint32_t i = 0; i < keyLen; i++) {
        uint8_t c = keyBytes[i];
        if (c >= 0x80u) isAscii = 0;
        if (c == '"' || c == '\\') {
            qbuf[qi++] = '\\';
            qbuf[qi++] = c;
        } else if (c < 0x20u) {
            switch (c) {
                case '\b': qbuf[qi++] = '\\'; qbuf[qi++] = 'b'; break;
                case '\f': qbuf[qi++] = '\\'; qbuf[qi++] = 'f'; break;
                case '\n': qbuf[qi++] = '\\'; qbuf[qi++] = 'n'; break;
                case '\r': qbuf[qi++] = '\\'; qbuf[qi++] = 'r'; break;
                case '\t': qbuf[qi++] = '\\'; qbuf[qi++] = 't'; break;
                default:
                    qbuf[qi++] = '\\'; qbuf[qi++] = 'u';
                    qbuf[qi++] = '0'; qbuf[qi++] = '0';
                    qbuf[qi++] = (uint8_t)CH_HEX_LOWER[(c >> 4) & 0xFu];
                    qbuf[qi++] = (uint8_t)CH_HEX_LOWER[c & 0xFu];
                    break;
            }
        } else {
            qbuf[qi++] = c;
        }
    }
    qbuf[qi++] = '"';
    qbuf[qi++] = ':';

    ChJsonPropDesc *pd = &desc->props[desc->propCount++];
    pd->quotedKey = qbuf;
    pd->child = &ch_json_no_slot;
    pd->quotedLen = qi;
    pd->atomId = atomId;
    pd->slot = (uint16_t)slot; /* the host gives no descriptor to a shape with a slot above 65,535 */
    pd->isAscii = isAscii;
    if (!isAscii) desc->allAsciiKeys = 0;
}

/* NULL when this file cannot write an object with the shape: the general serializer of the host
 * writes it (js_host_serialize). s->status is an error only when the memory is full. */
static __attribute__((noinline)) ChJsonShapeDesc *js_get_shape_desc_slow(JsonStringifier *s, uint32_t shapeId) {
    ChJsonCache *c = s->cache;
    if (__builtin_expect(CH_SHAPE_IS_DICT(shapeId), 0)) {
        if (!c->dictDescs) {
            c->dictDescs = (ChJsonDictDesc *)calloc(CH_JSON_DICT_DESC_CAP, sizeof(ChJsonDictDesc));
            if (!c->dictDescs) {
                js_set_err(s, CH_JSON_ERR_OOM, "Out of memory");
                return NULL;
            }
        }
        ChJsonDictDesc *e = &c->dictDescs[(shapeId * 2654435761u) >> 24];
        if (e->shapeId == shapeId && e->desc.populated) {
            e->useEpoch = c->dictDescEpoch;
            return &e->desc;
        }
        if (e->desc.populated && e->useEpoch == c->dictDescEpoch) {
            /* This call uses the entry for a different dictionary shape, and a writer can have
             * a pointer to it. */
            return NULL;
        }
        ch_json_free_desc_props(&e->desc);
        e->shapeId = 0;
        e->useEpoch = c->dictDescEpoch;
        e->desc.hasToJson = 0;
        e->desc.allAsciiKeys = 1;
        e->desc.shapeId = shapeId;
        if (s->host->shapeDescribe(s->vm, shapeId, &e->desc, ch_json_add_shape_prop, &e->desc.hasToJson) != 0) {
            ch_json_free_desc_props(&e->desc);
            return NULL;
        }
        e->desc.populated = 1;
        e->shapeId = shapeId;
        return &e->desc;
    }
    if (!c->shapeCache) {
        c->shapeCache = (ChJsonShapeSlot *)calloc(CH_JSON_SHAPE_CACHE_CAP, sizeof(ChJsonShapeSlot));
        if (!c->shapeCache) {
            js_set_err(s, CH_JSON_ERR_OOM, "Out of memory");
            return NULL;
        }
    }
    ChJsonShapeSlot *e = &c->shapeCache[CH_JSON_SHAPE_INDEX(shapeId)];
    if (e->desc.populated && e->shapeId == shapeId) {
        e->useEpoch = c->dictDescEpoch;
        return &e->desc;
    }
    if (e->desc.populated && e->useEpoch == c->dictDescEpoch) {
        /* This call uses the entry for a different shape, and a writer can still hold a pointer
         * to it. */
        return NULL;
    }
    ch_json_free_desc_props(&e->desc);
    e->shapeId = shapeId;
    e->useEpoch = c->dictDescEpoch;
    e->desc.hasToJson = 0;
    e->desc.allAsciiKeys = 1;
    e->desc.shapeId = shapeId;
    e->plainShapeId = CH_JSON_NO_SHAPE;
    if (s->host->shapeDescribe(s->vm, shapeId, &e->desc, ch_json_add_shape_prop, &e->desc.hasToJson) != 0) {
        ch_json_free_desc_props(&e->desc);
        return NULL;
    }
    e->desc.populated = 1;
    if (!e->desc.hasToJson) e->plainShapeId = shapeId;
    return &e->desc;
}

static __attribute__((always_inline)) inline ChJsonShapeDesc *js_get_shape_desc(JsonStringifier *s, uint32_t shapeId) {
    ChJsonCache *c = s->cache;
    if (__builtin_expect(!CH_SHAPE_IS_DICT(shapeId) && c->shapeCache != NULL, 1)) {
        ChJsonShapeSlot *e = &c->shapeCache[CH_JSON_SHAPE_INDEX(shapeId)];
        if (__builtin_expect(e->desc.populated && e->shapeId == shapeId, 1)) {
            e->useEpoch = c->dictDescEpoch;
            return &e->desc;
        }
    }
    return js_get_shape_desc_slow(s, shapeId);
}

/* True when the thread has less native stack left than script code in a host call needs. The limit is
 * the same as in JSVM.nativeStackIsLow. */
static __attribute__((noinline)) int js_native_stack_is_low(JsonStringifier *s) {
    if (s->stackLimit == 0) {
        uintptr_t low = 0;
        size_t size = 0;
        s->stackLimit = 1u;
        if (ch_thread_stack_bounds(&low, &size) && size != 0) {
            s->stackLimit = low + (size / 4u < ((size_t)256u << 10) ? size / 4u : ((size_t)256u << 10));
        }
    }
    uint8_t marker = 0;
    return (uintptr_t)(void *)&marker < s->stackLimit;
}

static __attribute__((noinline)) int js_push_stack(JsonStringifier *s, uint64_t objVal) {
    /* Cycle detection: compare heap pointer offsets */
    uint32_t off = (uint32_t)objVal;
    for (uint32_t i = 0; i < s->stackCount; i++) {
        if (__builtin_expect((uint32_t)s->stack[i] == off, 0)) {
            js_set_err(s, CH_JSON_ERR_CIRCULAR, "Converting circular structure to JSON");
            return 0;
        }
    }
    if (__builtin_expect(s->stackCount >= CH_JSON_MAX_DEPTH, 0) ||
        __builtin_expect(s->stackCount % 32u == 31u && js_native_stack_is_low(s), 0)) {
        js_set_err(s, CH_JSON_ERR_DEPTH, "Maximum call stack size exceeded");
        return 0;
    }
    if (__builtin_expect(s->stackCount >= s->stackCap, 0)) {
        uint32_t newCap = s->stackCap * 2u;
        uint64_t *next;
        if (s->stack == s->inlineStack) {
            next = (uint64_t *)malloc((size_t)newCap * sizeof(uint64_t));
            if (!next) { js_set_err(s, CH_JSON_ERR_OOM, "Out of memory"); return 0; }
            memcpy(next, s->inlineStack, (size_t)s->stackCount * sizeof(uint64_t));
        } else {
            next = (uint64_t *)realloc(s->stack, (size_t)newCap * sizeof(uint64_t));
            if (!next) { js_set_err(s, CH_JSON_ERR_OOM, "Out of memory"); return 0; }
        }
        s->stack = next;
        s->stackCap = newCap;
    }
    s->stack[s->stackCount++] = objVal;
    return 1;
}

static inline void js_pop_stack(JsonStringifier *s) {
    s->stackCount--;
}

static inline int js_val_is_omitted(const uint8_t *cage, uint64_t v) {
    if (v == CH_ETAG_UNDEFINED || v == CH_ETAG_EMPTY) return 1;
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_CLOSURE) return 1;
    if (ptag == CH_PTAG_CELL) {
        uint32_t off = (uint32_t)v;
        if (off != 0) {
            ChCellHeader hdr;
            memcpy(&hdr, cage + off, sizeof(hdr));
            if (hdr.kind == CH_CELL_SYMBOL) return 1;
        }
    }
    if (ptag == CH_PTAG_OBJECT) {
        uint32_t off = (uint32_t)v;
        ChCellHeader hdr;
        memcpy(&hdr, cage + off, sizeof(hdr));
        if (hdr.kind == CH_CELL_NATIVE_FN) return 1;
    }
    return 0;
}

static inline uint32_t js_read_obj_slot(const uint8_t *cage, uint32_t objOff, const ChObjectCell *obj, uint16_t slot) {
    uint32_t sv = CH_SV_EMPTY;
    if (__builtin_expect(slot < obj->header.aux, 1)) {
        memcpy(&sv, cage + objOff + sizeof(ChObjectCell) + (uint32_t)slot * 4u, sizeof(sv));
    } else if (obj->overflow != 0) {
        uint32_t ovfIdx = (uint32_t)slot - (uint32_t)obj->header.aux;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + obj->overflow, sizeof(ovf));
        if (ovfIdx < ovf.len) {
            memcpy(&sv, cage + obj->overflow + sizeof(ChSmallValueArrayCell) + ovfIdx * 4u, sizeof(sv));
        }
    }
    return sv;
}

/* JSON.stringify applies `toJSON` to each object, function, and BigInt. The method is almost
 * always inherited (Date.prototype, a class), and a shape does not know the prototype of its
 * objects. So a fast path needs three facts: the shape has no `toJSON`, the prototype chain has
 * no `toJSON` (cleanProtos), and this file can write the value. All other values use
 * js_write_general, which calls the host for each step.
 *
 * A host call can run script code: the script can change each object that a writer is in the
 * middle of, and a GC can move it. So a writer compares s->hostCalls after each value. If it
 * changed, the writer reads its object again from s->stack. The descriptor of an object is
 * correct only while the object keeps its shape: after a change, the writer reads the other
 * properties by name.
 * @ref LLP 0003#json-stringify -- which values the C writer can write */
static __attribute__((noinline)) int js_proto_is_clean_slow(JsonStringifier *s, uint32_t proto) {
    const uint8_t *cage = s->vm->cageBase;
    for (uint32_t cur = proto; cur != 0;) {
        ChObjectCell cell;
        memcpy(&cell, cage + cur, sizeof(cell));
        /* A proxy or a function in the chain needs the general lookup. */
        if (cell.header.kind != CH_CELL_OBJECT) return 0;
        uint32_t shapeId = cell.header.extra;
        uint32_t *known = &s->cache->lacksToJson[(shapeId * 2654435761u) >> 26];
        if (*known != shapeId + 1u) {
            if (!s->host->shapeLacksToJSON(s->vm, shapeId)) return 0;
            if (!CH_SHAPE_IS_DICT(shapeId)) *known = shapeId + 1u;
        }
        cur = cell.proto;
    }
    s->cleanProtos[CH_JSON_CLEAN_PROTO_INDEX(proto)] = proto;
    return 1;
}

/* `last` is the prototype of the last object of the same kind that the call found clean. */
static __attribute__((always_inline)) inline int js_proto_is_clean(JsonStringifier *s, uint32_t *last, uint32_t proto) {
    if (__builtin_expect(*last == proto, 1)) return 1;
    if (s->cleanProtos[CH_JSON_CLEAN_PROTO_INDEX(proto)] != proto && !js_proto_is_clean_slow(s, proto)) return 0;
    *last = proto;
    return 1;
}

/* The descriptor of an object that this file can write and that has no `toJSON`, or NULL. */
static __attribute__((always_inline)) inline ChJsonShapeDesc *js_plain_object_desc(JsonStringifier *s, uint32_t objOff, uint32_t shapeId) {
    ChJsonShapeDesc *desc = js_get_shape_desc(s, shapeId);
    if (__builtin_expect(desc == NULL || desc->hasToJson, 0)) return NULL;
    uint32_t proto;
    memcpy(&proto, s->vm->cageBase + objOff + offsetof(ChObjectCell, proto), sizeof(proto));
    return __builtin_expect(js_proto_is_clean(s, &s->lastCleanProto, proto), 1) ? desc : NULL;
}

static __attribute__((always_inline)) inline int js_is_plain_array(JsonStringifier *s, const uint8_t *cage, uint32_t arrOff, uint8_t flags) {
    if (__builtin_expect((flags & CH_FLAG_ARRAY_HAS_PROPS) != 0, 0)) return 0;
    uint32_t proto;
    memcpy(&proto, cage + arrOff + offsetof(ChArrayCell, proto), sizeof(proto));
    return js_proto_is_clean(s, &s->lastCleanArrayProto, proto);
}

/* True for a closure without own properties, and without a `toJSON` from Function.prototype. */
static __attribute__((always_inline)) inline int js_is_plain_closure(JsonStringifier *s, uint32_t closureOff) {
    ChClosureCell cl;
    memcpy(&cl, s->vm->cageBase + closureOff, sizeof(cl));
    return cl.pad == 0 && (s->cleanProtos[CH_JSON_CLEAN_PROTO_INDEX(s->vm->functionProto)] == s->vm->functionProto || js_proto_is_clean_slow(s, s->vm->functionProto));
}

/* Call this before each host callback that can run script code or a GC. */
static void js_begin_host_call(JsonStringifier *s) {
    s->hostCalls++;
    memset(s->cleanProtos, 0, sizeof(s->cleanProtos));
    s->lastCleanProto = s->lastCleanArrayProto = 0;
    s->vm->cTempRoots = s->stack;
    s->vm->cTempRootCount = s->stackCount;
}

static int js_host_threw(JsonStringifier *s) {
    js_set_err(s, CH_JSON_ERR_THROWN, "exception");
    return 0;
}

/* True when the host must write `v`, a value after `toJSON`: a proxy, a wrapper object of a
 * primitive value, JSON.rawJSON, a BigInt (the host throws), and rare kinds of objects. */
static int js_needs_host(JsonStringifier *s, uint64_t v) {
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag != CH_PTAG_OBJECT && ptag != CH_PTAG_CELL) return 0;
    uint32_t off = (uint32_t)v;
    if (off == 0) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, s->vm->cageBase + off, sizeof(hdr));
    if (ptag == CH_PTAG_CELL) return hdr.kind == CH_CELL_BIGINT;
    switch (hdr.kind) {
        case CH_CELL_OBJECT:
            return js_get_shape_desc(s, hdr.extra) == NULL;
        case CH_CELL_HOST_OBJECT: {
            ChHostObjectCell ho;
            memcpy(&ho, s->vm->cageBase + off, sizeof(ho));
            return ho.expando != 0;
        }
        case CH_CELL_ARRAY:
        case CH_CELL_NATIVE_FN:
            return 0;
        case CH_CELL_TYPED_ARRAY:
            return (hdr.flags & CH_FLAG_TA_HAS_PROPS) != 0; /* also named properties */
        default:
            return 1;
    }
}

/* Writes the separator, the indentation, and the key of a property. */
static int js_begin_prop(JsonStringifier *s, const ChJsonPropDesc *pd, uint8_t *wroteAny) {
    if (*wroteAny && !js_putc(s, ',')) return 0;
    if (s->spaceLen > 0 && !js_write_indent(s, s->depth)) return 0;
    if (!pd->isAscii) s->isAscii = 0;
    if (!js_puts(s, pd->quotedKey, pd->quotedLen)) return 0;
    if (s->spaceLen > 0 && !js_putc(s, ' ')) return 0;
    *wroteAny = 1;
    return 1;
}

static int js_write_value(JsonStringifier *s, uint64_t v);
static int js_write_array(JsonStringifier *s, uint64_t arrVal);

/* Writes any value by the rules of SerializeJSONProperty, without the replacer. `pd` is the
 * property, or NULL for an array element and for the root value. JSON leaves out some values: then
 * this function writes nothing for a property and for the root value (*wroteAny stays the same),
 * and "null" for an array element. */
static __attribute__((noinline)) int js_write_general(
    JsonStringifier *s,
    uint64_t v,
    uint32_t key,
    uint32_t keyKind,
    const ChJsonPropDesc *pd,
    uint8_t *wroteAny
) {
    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_OBJECT || ptag == CH_PTAG_CLOSURE || ptag == CH_PTAG_CELL) {
        js_begin_host_call(s);
        if (s->host->applyToJSON(s->vm, v, key, keyKind, &v) != 0) return js_host_threw(s);
    }
    int isHostText = js_needs_host(s, v);
    if (s->status != CH_JSON_OK) return 0;
    uint64_t text = CH_ETAG_UNDEFINED;
    if (isHostText) {
        js_begin_host_call(s);
        if (s->host->serializeValue(s->vm, v, s->depth, &text) != 0) return js_host_threw(s);
    }
    if (isHostText ? text == CH_ETAG_UNDEFINED : js_val_is_omitted(s->vm->cageBase, v)) {
        return keyKind == CH_JSON_KEY_INDEX ? js_puts(s, "null", 4u) : 1;
    }
    if (pd && !js_begin_prop(s, pd, wroteAny)) return 0;
    *wroteAny = 1;
    if (isHostText) {
        uint32_t len = 0;
        uint8_t flags = 0;
        const uint8_t *bytes = ch_json_str_bytes(s->vm->cageBase, text, &len, &flags);
        if ((flags & CH_FLAG_ASCII) == 0) s->isAscii = 0;
        return js_puts(s, (const char *)bytes, len);
    }
    return js_write_value(s, v);
}

/* Reads property `pd` of the object at s->stack[stackIdx] by name, and writes it. */
static __attribute__((noinline)) int js_write_named(
    JsonStringifier *s, uint32_t stackIdx, const ChJsonPropDesc *pd, uint8_t *wroteAny
) {
    uint64_t v = CH_ETAG_UNDEFINED;
    js_begin_host_call(s);
    if (s->host->getProperty(s->vm, s->stack[stackIdx], pd->atomId, CH_JSON_KEY_ATOM, &v) != 0) return js_host_threw(s);
    return js_write_general(s, v, pd->atomId, CH_JSON_KEY_ATOM, pd, wroteAny);
}

/* Reads element `index` of the array at s->stack[stackIdx] by the general rules, and writes it. */
static __attribute__((noinline)) int js_write_indexed(JsonStringifier *s, uint32_t stackIdx, uint32_t index) {
    uint64_t v = CH_ETAG_UNDEFINED;
    uint8_t wroteAny = 0;
    js_begin_host_call(s);
    if (s->host->getProperty(s->vm, s->stack[stackIdx], index, CH_JSON_KEY_INDEX, &v) != 0) return js_host_threw(s);
    return js_write_general(s, v, index, CH_JSON_KEY_INDEX, NULL, &wroteAny);
}

/* Writes a primitive value. */
static int js_write_sv(JsonStringifier *s, uint32_t sv) {
    switch (sv & CH_STAG_MASK) {
        case CH_STAG_SMI:
            return js_write_i64(s, (int64_t)(((int32_t)sv) >> 3));
        case CH_STAG_STRING: {
            uint32_t slen = 0;
            uint8_t sflags = 0;
            const uint8_t *bytes = ch_json_str_bytes(s->vm->cageBase, CH_PTAG_STRING | (uint64_t)(sv & ~7u), &slen, &sflags);
            return js_write_quoted_bytes(s, bytes, slen, (sflags & CH_FLAG_ASCII) ? 1u : 0u);
        }
        case CH_STAG_IMMEDIATE: {
            uint32_t imm = sv >> 3;
            if (imm == 3u) return js_puts(s, "false", 5u);
            if (imm == 4u) return js_puts(s, "true", 4u);
            return js_puts(s, "null", 4u);
        }
        case CH_STAG_BOXED_DOUBLE: {
            double d;
            memcpy(&d, s->vm->cageBase + (sv & ~7u) + 8u, sizeof(d));
            return js_write_double(s, d);
        }
        default:
            return js_puts(s, "null", 4u);
    }
}

static int js_write_object_desc(JsonStringifier *s, uint64_t objVal, ChJsonShapeDesc *desc);

/* Not 0 when one of the 8 ASCII bytes of `x` is a quote, a backslash, or a control character. */
static inline uint64_t js_word_needs_escape(uint64_t x) {
    const uint64_t ones = UINT64_C(0x0101010101010101);
    return (((x ^ (ones * '"')) - ones) | ((x ^ (ones * '\\')) - ones) | (x - ones * 0x20u)) & (ones * 0x80u);
}

/* Fast unchecked quoted ASCII string writer into pre-reserved dst (caller ensures >= len + 2 bytes).
 * Returns updated dst on clean string, or NULL with *outEscPos set to first escape index (prefix already written).
 * The last bytes of a string use loads that overlap, so no load goes outside the string. */
static inline uint8_t *js_emit_quoted_ascii_unchecked(
    uint8_t * __restrict dst,
    const uint8_t * __restrict bytes,
    uint32_t len,
    uint32_t *outEscPos
) {
    *dst++ = '"';
    uint32_t i = 0;
#if CH_JSON_NEON
    if (len >= 16u) {
        const uint8x16_t vQuote = vdupq_n_u8('"');
        const uint8x16_t vSlash = vdupq_n_u8('\\');
        const uint8x16_t vCtrl  = vdupq_n_u8(0x20u);
        while (i + 16u <= len) {
            uint8x16_t chunk = vld1q_u8(bytes + i);
            uint8x16_t special = vorrq_u8(
                vorrq_u8(vceqq_u8(chunk, vQuote), vceqq_u8(chunk, vSlash)),
                vcltq_u8(chunk, vCtrl)
            );
            vst1q_u8(dst + i, chunk);
            uint8x8_t narrow = vshrn_n_u16(vreinterpretq_u16_u8(special), 4);
            uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(narrow), 0);
            if (__builtin_expect(mask != 0, 0)) {
                *outEscPos = i + (uint32_t)(__builtin_ctzll(mask) >> 2);
                return NULL;
            }
            i += 16u;
        }
    }
#else
    for (; i + 16u <= len; i += 16u) {
        uint64_t a, b;
        memcpy(&a, bytes + i, 8u);
        memcpy(&b, bytes + i + 8u, 8u);
        if (__builtin_expect((js_word_needs_escape(a) | js_word_needs_escape(b)) != 0u, 0)) goto escape;
        memcpy(dst + i, &a, 8u);
        memcpy(dst + i + 8u, &b, 8u);
    }
#endif
    /* Fewer than 16 bytes are left, so two loads of 8 bytes read all of them. */
    const uint32_t rest = len - i;
    if (rest >= 8u) {
        uint64_t a, b;
        memcpy(&a, bytes + i, 8u);
        memcpy(&b, bytes + len - 8u, 8u);
        if (__builtin_expect((js_word_needs_escape(a) | js_word_needs_escape(b)) != 0u, 0)) goto escape;
        memcpy(dst + i, &a, 8u);
        memcpy(dst + len - 8u, &b, 8u);
    } else if (rest >= 4u) {
        uint32_t a, b;
        memcpy(&a, bytes + i, 4u);
        memcpy(&b, bytes + len - 4u, 4u);
        if (__builtin_expect(js_word_needs_escape((uint64_t)a | ((uint64_t)b << 32)) != 0u, 0)) goto escape;
        memcpy(dst + i, &a, 4u);
        memcpy(dst + len - 4u, &b, 4u);
    } else {
        while (i < len) {
            uint8_t c = bytes[i];
            if (__builtin_expect(c == '"' || c == '\\' || c < 0x20u, 0)) goto escape;
            dst[i] = c;
            i++;
        }
    }
    dst[len] = '"';
    return dst + len + 1u;

escape:
    while (bytes[i] != '"' && bytes[i] != '\\' && bytes[i] >= 0x20u) {
        dst[i] = bytes[i];
        i++;
    }
    *outEscPos = i;
    return NULL;
}

/* The elements of the array when each of them is in the dense storage. NULL when the host must
 * read them by index: after a gap or `arr.length = n`, with accessors, and when script code
 * changed the array while a writer was in the middle of it. */
static const uint32_t *js_dense_elements(JsonStringifier *s, uint32_t arrOff, uint32_t len) {
    const uint8_t *cage = s->vm->cageBase;
    ChArrayCell arr;
    memcpy(&arr, cage + arrOff, sizeof(arr));
    if ((arr.header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || arr.storage == 0 || arr.header.aux == CH_ELEM_PACKED_DOUBLE) {
        return NULL;
    }
    ChSmallValueArrayCell storage;
    memcpy(&storage, cage + arr.storage, sizeof(storage));
    if (storage.len < len) return NULL;
    return (const uint32_t *)(cage + arr.storage + sizeof(ChSmallValueArrayCell));
}

/* 1 when the hole at `index` of an array reads as undefined: no prototype has an element there. */
static __attribute__((noinline)) int js_hole_is_undefined(const JsonStringifier *s, uint32_t arrOff, uint32_t index) {
    return ch_number_key_absent(s->vm, s->vm->cageBase, CH_PTAG_OBJECT | (uint64_t)arrOff, ch_f64_to_u64((double)index));
}

/* Writes the elements [start, len) of an array, with and without indentation, also after a host call. */
static __attribute__((noinline)) int js_write_array_elements(JsonStringifier *s, uint32_t stackIdx, uint32_t start, uint32_t len) {
    const uint8_t *cage = s->vm->cageBase;
    uint32_t arrOff = (uint32_t)s->stack[stackIdx];
    ChArrayCell arr;
    memcpy(&arr, cage + arrOff, sizeof(arr));
    uint32_t stLen = 0;
    /* `len` has the same offset in both storage kinds. */
    if (arr.storage != 0) memcpy(&stLen, cage + arr.storage + offsetof(ChSmallValueArrayCell, len), 4);
    if (__builtin_expect(stLen < len && len > CH_ARRAY_DENSE_LIMIT, 0)) {
        js_set_err(s, CH_JSON_ERR_OOM, "Out of memory");
        return 0;
    }

    if (arr.header.aux == CH_ELEM_PACKED_DOUBLE && stLen >= len && (arr.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0) {
        const double *elems = (const double *)(cage + arr.storage + sizeof(ChDoubleArrayCell));
        for (uint32_t i = start; i < len; i++) {
            if (i > 0 && !js_putc(s, ',')) return 0;
            if (s->spaceLen > 0 && !js_write_indent(s, s->depth)) return 0;
            if (!js_write_double(s, elems[i])) return 0;
        }
        return 1;
    }

    const uint32_t *slots = js_dense_elements(s, arrOff, len);
    uint32_t seenHostCalls = s->hostCalls;
    for (uint32_t i = start; i < len; i++) {
        if (i > 0) {
            if (__builtin_expect(s->len < s->cap, 1)) {
                s->buf[s->len++] = ',';
            } else if (!js_putc(s, ',')) {
                return 0;
            }
        }
        if (s->spaceLen > 0 && !js_write_indent(s, s->depth)) return 0;
        if (__builtin_expect(s->hostCalls != seenHostCalls, 0)) {
            seenHostCalls = s->hostCalls;
            cage = s->vm->cageBase;
            slots = js_dense_elements(s, (uint32_t)s->stack[stackIdx], len);
        }
        if (__builtin_expect(slots == NULL, 0)) {
            if (!js_write_indexed(s, stackIdx, i)) return 0;
            continue;
        }
        uint32_t sv = slots[i];
        uint32_t tag = sv & CH_STAG_MASK;
        if (tag == CH_STAG_STRING) {
            uint32_t slen = 0;
            uint8_t sflags = 0;
            const uint8_t *bytes = ch_json_str_bytes(cage, CH_PTAG_STRING | (uint64_t)(sv & ~7u), &slen, &sflags);
            if (__builtin_expect((sflags & CH_FLAG_ASCII) != 0 && s->cap - s->len >= (size_t)slen + 2u, 1)) {
                uint32_t escPos = 0;
                uint8_t *nextDst = js_emit_quoted_ascii_unchecked(s->buf + s->len, bytes, slen, &escPos);
                if (__builtin_expect(nextDst != NULL, 1)) {
                    s->len = (size_t)(nextDst - s->buf);
                } else {
                    s->len += 1u + (size_t)escPos;
                    if (!js_write_quoted_escaped(s, bytes, slen, escPos)) return 0;
                }
            } else if (!js_write_quoted_bytes(s, bytes, slen, (sflags & CH_FLAG_ASCII) ? 1u : 0u)) {
                return 0;
            }
        } else if (tag == CH_STAG_OBJECT || tag == CH_STAG_CLOSURE || tag == CH_STAG_CELL) {
            uint32_t eoff = sv & ~7u;
            ChCellHeader ehdr;
            memcpy(&ehdr, cage + eoff, sizeof(ehdr));
            if (__builtin_expect(ehdr.kind == CH_CELL_OBJECT, 1)) {
                ChJsonShapeDesc *edesc = js_plain_object_desc(s, eoff, ehdr.extra);
                if (__builtin_expect(edesc != NULL, 1)) {
                    if (!js_write_object_desc(s, CH_PTAG_OBJECT | (uint64_t)eoff, edesc)) return 0;
                    continue;
                }
                if (s->status != CH_JSON_OK) return 0;
            } else if (ehdr.kind == CH_CELL_ARRAY && js_is_plain_array(s, cage, eoff, ehdr.flags)) {
                if (!js_write_array(s, CH_PTAG_OBJECT | (uint64_t)eoff)) return 0;
                continue;
            } else if (ehdr.kind == CH_CELL_ACCESSOR) {
                if (!js_write_indexed(s, stackIdx, i)) return 0;
                continue;
            }
            uint8_t wroteAny = 0;
            if (!js_write_general(s, ch_unpack_sv(cage, sv), i, CH_JSON_KEY_INDEX, NULL, &wroteAny)) return 0;
        } else if (__builtin_expect(sv == CH_SV_EMPTY, 0) && !js_hole_is_undefined(s, (uint32_t)s->stack[stackIdx], i)) {
            if (!js_write_indexed(s, stackIdx, i)) return 0;
        } else if (!js_write_sv(s, sv)) { /* a number, a boolean, null, or undefined ("null") */
            return 0;
        }
    }
    return 1;
}

static uint8_t *js_write_compact(JsonStringifier *s, uint8_t *dst, uint32_t off, const ChJsonShapeDesc *desc);

static int js_write_array(JsonStringifier *s, uint64_t arrVal) {
    if (__builtin_expect(s->spaceLen == 0, 1)) {
        uint8_t *const end = js_write_compact(s, s->buf + s->len, (uint32_t)arrVal, NULL);
        if (__builtin_expect(end == NULL, 0)) return 0;
        s->len = (size_t)(end - s->buf);
        return 1;
    }
    uint32_t len;
    memcpy(&len, s->vm->cageBase + (uint32_t)arrVal + offsetof(ChCellHeader, extra), sizeof(len));
    if (!js_push_stack(s, arrVal)) return 0;
    uint32_t stackIdx = s->stackCount - 1u;
    int ok;
    if (len == 0) {
        ok = js_puts(s, "[]", 2u);
    } else {
        ok = js_putc(s, '[');
        if (ok) {
            s->depth++;
            ok = js_write_array_elements(s, stackIdx, 0, len);
            s->depth--;
        }
        ok = ok && js_write_indent(s, s->depth) && js_putc(s, ']');
    }
    js_pop_stack(s);
    return ok;
}

/* The object of a writer. `inlineSlots` points into the cage. */
typedef struct {
    const uint8_t *cage;
    const uint32_t *inlineSlots;
    ChObjectCell cell;
    uint32_t off;
} JsonObjectView;

static inline void js_load_object(JsonStringifier *s, uint32_t stackIdx, JsonObjectView *o) {
    o->cage = s->vm->cageBase;
    o->off = (uint32_t)s->stack[stackIdx];
    memcpy(&o->cell, o->cage + o->off, sizeof(o->cell));
    o->inlineSlots = (const uint32_t *)(o->cage + o->off + sizeof(ChObjectCell));
}

/* What a writer does with a property value that is not a string, a number, a boolean, or null. */
typedef enum {
    CH_JSON_CHILD_SKIP = 0,     /* JSON leaves it out */
    CH_JSON_CHILD_OBJECT = 1,   /* js_write_object_desc with *outDesc */
    CH_JSON_CHILD_ARRAY = 2,    /* js_write_array */
    CH_JSON_CHILD_GENERAL = 3,  /* js_write_general, or js_write_named for an accessor */
    CH_JSON_CHILD_ACCESSOR = 4
} JsonChildKind;

static __attribute__((always_inline)) inline JsonChildKind js_classify_child(JsonStringifier *s, const uint8_t *cage, uint32_t sv, ChJsonShapeDesc **outDesc) {
    uint32_t off = sv & ~7u;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (__builtin_expect(hdr.kind == CH_CELL_OBJECT, 1)) {
        *outDesc = js_plain_object_desc(s, off, hdr.extra);
        return __builtin_expect(*outDesc != NULL, 1) ? CH_JSON_CHILD_OBJECT : CH_JSON_CHILD_GENERAL;
    }
    if (hdr.kind == CH_CELL_ARRAY) {
        return js_is_plain_array(s, cage, off, hdr.flags) ? CH_JSON_CHILD_ARRAY : CH_JSON_CHILD_GENERAL;
    }
    if (hdr.kind == CH_CELL_CLOSURE) {
        return js_is_plain_closure(s, off) ? CH_JSON_CHILD_SKIP : CH_JSON_CHILD_GENERAL;
    }
    return hdr.kind == CH_CELL_ACCESSOR ? CH_JSON_CHILD_ACCESSOR : CH_JSON_CHILD_GENERAL;
}

/* Writes the properties [i, propCount) of the object, also after a host call, which possibly changed the
 * object: `shapeId` is the shape of `desc`, and `seenHostCalls` is s->hostCalls at the time of the load of
 * the object. js_write_props_indented uses it for all properties, and js_write_props_compact for the
 * properties after a host call. */
static __attribute__((noinline)) int js_write_props_general(
    JsonStringifier *s, uint32_t stackIdx, const ChJsonShapeDesc *desc, uint32_t shapeId, uint32_t i, uint8_t *wroteAny
) {
    JsonObjectView o;
    js_load_object(s, stackIdx, &o);
    uint32_t seenHostCalls = s->hostCalls;
    uint8_t byName = o.cell.header.extra != shapeId;
    for (; i < desc->propCount; i++) {
        if (__builtin_expect(s->hostCalls != seenHostCalls, 0)) {
            seenHostCalls = s->hostCalls;
            js_load_object(s, stackIdx, &o);
            byName = o.cell.header.extra != shapeId;
        }
        const ChJsonPropDesc *pd = &desc->props[i];
        if (__builtin_expect(byName, 0)) {
            if (!js_write_named(s, stackIdx, pd, wroteAny)) return 0;
            continue;
        }
        uint32_t sv = js_read_obj_slot(o.cage, o.off, &o.cell, pd->slot);
        uint32_t tag = sv & CH_STAG_MASK;
        if (sv == CH_SV_UNDEFINED || sv == CH_SV_EMPTY) continue;
        ChJsonShapeDesc *childDesc = NULL;
        JsonChildKind child = CH_JSON_CHILD_SKIP;
        if (tag == CH_STAG_OBJECT || tag == CH_STAG_CLOSURE || tag == CH_STAG_CELL) {
            child = js_classify_child(s, o.cage, sv, &childDesc);
            if (s->status != CH_JSON_OK) return 0;
            if (child == CH_JSON_CHILD_SKIP) continue;
            if (child == CH_JSON_CHILD_ACCESSOR) {
                if (!js_write_named(s, stackIdx, pd, wroteAny)) return 0;
                continue;
            }
            if (child == CH_JSON_CHILD_GENERAL) {
                if (!js_write_general(s, ch_unpack_sv(o.cage, sv), pd->atomId, CH_JSON_KEY_ATOM, pd, wroteAny)) return 0;
                continue;
            }
        }
        if (!js_begin_prop(s, pd, wroteAny)) return 0;
        uint64_t childVal = CH_PTAG_OBJECT | (uint64_t)(sv & ~7u);
        int ok = child == CH_JSON_CHILD_OBJECT ? js_write_object_desc(s, childVal, childDesc)
            : child == CH_JSON_CHILD_ARRAY     ? js_write_array(s, childVal)
                                               : js_write_sv(s, sv);
        if (!ok) return 0;
    }
    return 1;
}

static __attribute__((noinline)) int js_write_props_indented(JsonStringifier *s, uint32_t stackIdx, const ChJsonShapeDesc *desc) {
    ChCellHeader header;
    memcpy(&header, s->vm->cageBase + (uint32_t)s->stack[stackIdx], sizeof(header));
    uint8_t wroteAny = 0;
    if (!js_putc(s, '{')) return 0;
    s->depth++;
    if (!js_write_props_general(s, stackIdx, desc, header.extra, 0u, &wroteAny)) return 0;
    s->depth--;
    if (wroteAny && !js_write_indent(s, s->depth)) return 0;
    return js_putc(s, '}');
}

/* The free bytes that js_write_compact makes sure of before each property (more than the key) and before each
 * element. A value that it writes itself, with a comma, needs at most 37. Each end of an object or an array
 * after it needs one byte more, for at most CH_JSON_FRAMES objects. */
#define CH_JSON_PROP_ROOM 64u
#define CH_JSON_FRAMES    8u

/* An object or an array that js_write_compact is in the middle of. */
typedef struct {
    const void *at;              /* the next property (ChJsonPropDesc) or the next element (uint32_t) */
    const void *end;
    const ChJsonShapeDesc *desc; /* NULL for an array */
    uint32_t off;
    uint32_t len;                /* the length of an array */
} JsonFrame;

/* Sets s->len to `dst`, makes room for `need` bytes, and returns the new `dst`, or NULL. */
static uint8_t *js_make_room(JsonStringifier *s, uint8_t *dst, size_t need) {
    s->len = (size_t)(dst - s->buf);
    return js_reserve(s, need) ? s->buf + s->len : NULL;
}

/* Adds the objects of the frames up to `last` to s->stack, from index `base`, which finds a cycle. An entry that is
 * there already, above equal entries, was compared with the entries below it before. */
static __attribute__((noinline)) int js_sync_stack(JsonStringifier *s, const JsonFrame *frames, uint32_t base, const JsonFrame *last) {
    const uint32_t level = (uint32_t)(last - frames);
    uint32_t i = 0;
    while (i <= level && base + i < s->stackCount && s->stack[base + i] == (CH_PTAG_OBJECT | (uint64_t)frames[i].off)) i++;
    s->stackCount = base + i;
    for (; i <= level; i++) {
        if (!js_push_stack(s, CH_PTAG_OBJECT | (uint64_t)frames[i].off)) return 0;
    }
    return 1;
}

/* js_make_room for js_write_compact. The search for a cycle is here too, because the text of a cycle grows. */
static __attribute__((noinline)) uint8_t *js_make_room_in(
    JsonStringifier *s, uint8_t *dst, size_t need, const JsonFrame *frames, uint32_t base, const JsonFrame *last
) {
    return js_sync_stack(s, frames, base, last) ? js_make_room(s, dst, need) : NULL;
}

/* The functions with the name js_write_..._at write one value and a comma for js_write_compact. */

/* Writes a string that is not ASCII, that is long, or that has an escape. */
static __attribute__((noinline)) uint8_t *js_write_string_at(JsonStringifier *s, uint8_t *dst, uint32_t sv) {
    s->len = (size_t)(dst - s->buf);
    return js_write_sv(s, sv) && js_putc(s, ',') ? s->buf + s->len : NULL;
}

/* Writes a property with a function, a symbol, an accessor, or an object that is not plain, also its key. It
 * is the property before the next one of the last frame. */
static __attribute__((noinline)) uint8_t *js_write_special_at(
    JsonStringifier *s, uint8_t *dst, const JsonFrame *frames, uint32_t base, const JsonFrame *last, uint32_t sv
) {
    const ChJsonPropDesc *const pd = (const ChJsonPropDesc *)last->at - 1;
    ChJsonShapeDesc *childDesc = NULL;
    const JsonChildKind child = js_classify_child(s, s->vm->cageBase, sv, &childDesc);
    if (s->status != CH_JSON_OK) return NULL;
    if (child == CH_JSON_CHILD_SKIP) return dst;
    if (!js_sync_stack(s, frames, base, last)) return NULL;
    s->len = (size_t)(dst - s->buf);
    uint8_t wroteAny = 0;
    const int ok = child == CH_JSON_CHILD_ACCESSOR
        ? js_write_named(s, s->stackCount - 1u, pd, &wroteAny)
        : js_write_general(s, ch_unpack_sv(s->vm->cageBase, sv), pd->atomId, CH_JSON_KEY_ATOM, pd, &wroteAny);
    return ok && (!wroteAny || js_putc(s, ',')) ? s->buf + s->len : NULL;
}

/* Writes the elements [start, len) of the array of the last frame, when js_write_compact cannot write them:
 * numbers in a packed array, or an element that needs the host. */
static __attribute__((noinline)) uint8_t *js_write_elements_at(
    JsonStringifier *s, uint8_t *dst, const JsonFrame *frames, uint32_t base, const JsonFrame *last, uint32_t start
) {
    const uint8_t *const cage = s->vm->cageBase;
    const uint32_t len = last->len;
    ChArrayCell arr;
    memcpy(&arr, cage + last->off, sizeof(arr));
    if (arr.storage != 0 && arr.header.aux == CH_ELEM_PACKED_DOUBLE && (arr.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0) {
        uint32_t stLen;
        memcpy(&stLen, cage + arr.storage + offsetof(ChDoubleArrayCell, len), sizeof(stLen));
        if (stLen >= len) {
            const double *const values = (const double *)(cage + arr.storage + sizeof(ChDoubleArrayCell));
            for (uint32_t i = start; i < len; i++) {
                if (__builtin_expect((size_t)(s->buf + s->cap - dst) < CH_JSON_PROP_ROOM, 0) &&
                    (dst = js_make_room(s, dst, CH_JSON_PROP_ROOM)) == NULL) {
                    return NULL;
                }
                dst = js_emit_double_unchecked(dst, values[i]);
                *dst++ = ',';
            }
            return dst;
        }
    }
    if (!js_sync_stack(s, frames, base, last)) return NULL;
    s->len = (size_t)(dst - s->buf) - (start != 0u); /* js_write_array_elements writes the comma again */
    return js_write_array_elements(s, s->stackCount - 1u, start, len) && js_putc(s, ',') ? s->buf + s->len : NULL;
}

/* Writes an object or an array inside the last of CH_JSON_FRAMES frames. */
static __attribute__((noinline)) uint8_t *js_write_nested_at(
    JsonStringifier *s, uint8_t *dst, const JsonFrame *frames, uint32_t base, const JsonFrame *last, uint32_t off, const ChJsonShapeDesc *desc
) {
    if (!js_sync_stack(s, frames, base, last)) return NULL;
    dst = js_write_compact(s, dst, off, desc);
    if (dst == NULL) return NULL;
    s->len = (size_t)(dst - s->buf);
    return js_putc(s, ',') ? s->buf + s->len : NULL;
}

/* Writes the other properties and elements of all frames after a host call, which possibly changed the
 * objects. s->stack has the objects: the offsets in the frames are not correct after a GC. */
static __attribute__((noinline)) uint8_t *js_finish_compact(
    JsonStringifier *s, uint8_t *dst, const JsonFrame *frames, uint32_t base, const JsonFrame *last
) {
    s->len = (size_t)(dst - s->buf);
    for (const JsonFrame *f = last;; f--) {
        const uint32_t level = (uint32_t)(f - frames);
        if (f->desc != NULL) {
            uint8_t wroteAny = 0; /* the comma is there already */
            const uint32_t next = (uint32_t)((const ChJsonPropDesc *)f->at - f->desc->props);
            if (!js_write_props_general(s, base + level, f->desc, f->desc->shapeId, next, &wroteAny)) return NULL;
        } else if (f->at != f->end) {
            const uint32_t left = (uint32_t)((const uint32_t *)f->end - (const uint32_t *)f->at);
            s->len--; /* js_write_array_elements writes the comma again */
            if (!js_write_array_elements(s, base + level, f->len - left, f->len)) return NULL;
        }
        s->len -= s->buf[s->len - 1u] == ',';
        if (!js_putc(s, f->desc != NULL ? '}' : ']')) return NULL;
        s->stackCount = base + level;
        if (level == 0u) return s->buf + s->len;
        if (!js_putc(s, ',')) return NULL;
    }
}

/* The descriptor of a plain object in a property or an element, as js_plain_object_desc. `known` is the entry
 * of the last object there: most of the time, the next object has the same shape. */
static __attribute__((noinline)) ChJsonShapeDesc *js_child_desc_slow(JsonStringifier *s, ChJsonShapeSlot **known, uint32_t shapeId) {
    ChJsonShapeDesc *const desc = js_get_shape_desc(s, shapeId);
    if (desc == NULL || desc->hasToJson) return NULL;
    if (!CH_SHAPE_IS_DICT(shapeId)) *known = &s->cache->shapeCache[CH_JSON_SHAPE_INDEX(shapeId)];
    return desc;
}

static __attribute__((always_inline)) inline ChJsonShapeDesc *js_child_desc(
    JsonStringifier *s, const uint8_t *cage, ChJsonShapeSlot **known, uint32_t off, uint32_t shapeId
) {
    ChJsonShapeSlot *const slot = *known;
    ChJsonShapeDesc *desc;
    if (__builtin_expect(slot->plainShapeId == shapeId, 1)) {
        slot->useEpoch = s->cache->dictDescEpoch;
        desc = &slot->desc;
    } else if ((desc = js_child_desc_slow(s, known, shapeId)) == NULL) {
        return NULL;
    }
    uint32_t proto;
    memcpy(&proto, cage + off + offsetof(ChObjectCell, proto), sizeof(proto));
    return __builtin_expect(js_proto_is_clean(s, &s->lastCleanProto, proto), 1) ? desc : NULL;
}

/* Writes a number that is not a small integer. */
static __attribute__((noinline)) uint8_t *js_emit_boxed_double(uint8_t *dst, const uint8_t *cell) {
    double d;
    memcpy(&d, cell + 8u, sizeof(d));
    return js_emit_double_unchecked(dst, d);
}

#if CH_JSON_NEON
static const uint8_t js_iota[32] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
};

static __attribute__((always_inline)) inline uint8x16_t js_needs_escape(uint8x16_t text) {
    return vorrq_u8(vorrq_u8(vceqq_u8(text, vdupq_n_u8('"')), vceqq_u8(text, vdupq_n_u8('\\'))), vcltq_u8(text, vdupq_n_u8(0x20u)));
}
#endif

/* Writes a string of at most 32 ASCII bytes without an escape, and a comma. NULL for all other strings. It can
 * write 16 bytes after the first quote for a shorter string. */
static __attribute__((always_inline)) inline uint8_t *js_emit_short_string(uint8_t *dst, const uint8_t *cell) {
    ChCellHeader header;
    memcpy(&header, cell, sizeof(header));
    if (__builtin_expect(header.kind != CH_CELL_STRING_INLINE || (header.flags & CH_FLAG_ASCII) == 0 || header.extra > 32u, 0)) {
        return NULL;
    }
    const uint32_t len = header.extra;
    const uint8_t *const bytes = cell + sizeof(ChStringInlineCell);
#if CH_JSON_NEON
    /* The last 16 bytes of the string. A shorter string has the 16 bytes of the cell header before it. */
    _Static_assert(sizeof(ChStringInlineCell) >= 16u, "the load of a short string starts in its cell");
    uint8x16_t last = vld1q_u8(bytes + len - 16);
    if (len <= 16u) {
        last = vqtbx1q_u8(vdupq_n_u8(' '), last, vld1q_u8(js_iota + 16u - len));
        if (__builtin_expect(vmaxvq_u8(js_needs_escape(last)) != 0u, 0)) return NULL;
        vst1q_u8(dst + 1u, last);
    } else {
        const uint8x16_t first = vld1q_u8(bytes);
        if (__builtin_expect(vmaxvq_u8(vorrq_u8(js_needs_escape(first), js_needs_escape(last))) != 0u, 0)) return NULL;
        vst1q_u8(dst + 1u, first);
        vst1q_u8(dst + 1u + len - 16u, last);
    }
    dst[0] = '"';
    memcpy(dst + 1u + len, "\",", 2u);
    return dst + len + 3u;
#else
    uint32_t escPos;
    dst = js_emit_quoted_ascii_unchecked(dst, bytes, len, &escPos);
    if (__builtin_expect(dst == NULL, 0)) return NULL;
    *dst = ',';
    return dst + 1u;
#endif
}

/* Writes a small integer. It can write 4 bytes after the sign. */
static __attribute__((always_inline)) inline uint8_t *js_emit_smi(uint8_t *dst, uint32_t sv) {
    const int32_t i = (int32_t)sv >> 3;
    const uint32_t v = i < 0 ? 0u - (uint32_t)i : (uint32_t)i;
    *dst = '-';
    dst += i < 0;
    if (__builtin_expect(v >= 10000u, 0)) return js_emit_long_u64(dst, v);
    uint16_t high, low;
    memcpy(&high, CH_DIGITS2 + v / 100u * 2u, 2u);
    memcpy(&low, CH_DIGITS2 + v % 100u * 2u, 2u);
    /* No branch for the number of digits, because it changes from one number to the next. */
    const uint32_t digits = 1u + (v > 9u) + (v > 99u) + (v > 999u);
    const uint32_t text = ((uint32_t)high | ((uint32_t)low << 16)) >> (32u - digits * 8u);
    memcpy(dst, &text, 4u);
    return dst + digits;
}

/* The text of the values with the tag CH_STAG_IMMEDIATE, by number: no value, undefined, null, false, true. */
static const char js_immediate_text[8][8] = { "null,", "null,", "null,", "false,", "true,", "null,", "null,", "null," };

static __attribute__((always_inline)) inline uint8_t *js_emit_immediate(uint8_t *dst, uint32_t sv) {
    memcpy(dst, js_immediate_text[(sv >> 3) & 7u], 8u);
    return dst + 5u + (sv == CH_SV_FALSE);
}

static inline uint32_t js_read_overflow_slot(const uint8_t *cage, uint32_t objOff, uint32_t index) {
    uint32_t overflow, len, sv = CH_SV_EMPTY;
    memcpy(&overflow, cage + objOff + offsetof(ChObjectCell, overflow), sizeof(overflow));
    if (overflow == 0) return sv;
    memcpy(&len, cage + overflow + offsetof(ChSmallValueArrayCell, len), sizeof(len));
    if (index < len) memcpy(&sv, cage + overflow + sizeof(ChSmallValueArrayCell) + index * 4u, sizeof(sv));
    return sv;
}

/* True when the buffer is still the same and has room for the next value after `dst`. */
static __attribute__((always_inline)) inline int js_has_same_room(const JsonStringifier *s, const uint8_t *dst, const uint8_t *limit) {
    return dst != NULL && limit == s->buf + s->cap - CH_JSON_PROP_ROOM && dst <= limit;
}

/* Writes a plain object, or a plain array when `desc` is NULL, without indentation at `dst`. Returns the end of
 * the text, or NULL for an error. The plain objects and arrays inside it get a frame and no call.
 *
 * The text always has a comma after a value, and the end of the object or the array replaces it. s->len and
 * s->stack are not correct while this function runs: the functions that it calls set them. After a host call,
 * js_finish_compact writes everything that is left.
 * @ref LLP 0003#json-stringify -- why the search for a cycle can be late */
static __attribute__((noinline)) uint8_t *js_write_compact(JsonStringifier *s, uint8_t *dst, uint32_t off, const ChJsonShapeDesc *desc) {
    const uint32_t base = s->stackCount, hostCalls = s->hostCalls;
    if (__builtin_expect(base >= CH_JSON_MAX_DEPTH || (base >= 24u && js_native_stack_is_low(s)), 0)) {
        /* js_push_stack finds a cycle first, and it also has a limit for the native stack. */
        if (js_push_stack(s, CH_PTAG_OBJECT | (uint64_t)off)) js_set_err(s, CH_JSON_ERR_DEPTH, "Maximum call stack size exceeded");
        return NULL;
    }
    JsonFrame frames[CH_JSON_FRAMES];
    JsonFrame *f = frames;
    JsonFrame *const lastFrame = frames + (CH_JSON_MAX_DEPTH - base < CH_JSON_FRAMES ? CH_JSON_MAX_DEPTH - base : CH_JSON_FRAMES) - 1u;
    const uint8_t *const cage = s->vm->cageBase;
    if (__builtin_expect((size_t)(s->buf + s->cap - dst) < CH_JSON_PROP_ROOM, 0) &&
        (dst = js_make_room(s, dst, CH_JSON_PROP_ROOM)) == NULL) {
        return NULL;
    }
    uint8_t *limit = s->buf + s->cap - CH_JSON_PROP_ROOM;
    ChJsonShapeSlot *elementSlot = &ch_json_no_slot;
    ChJsonPropDesc *pd, *pdEnd;
    const uint32_t *slots, *el, *elEnd;
    uint32_t inlineCount, sv, childOff;
    const ChJsonShapeDesc *childDesc;

open:
    if (desc == NULL) goto openArray;
    if (__builtin_expect(!desc->allAsciiKeys, 0)) s->isAscii = 0;
    *dst++ = '{';
    pd = desc->props;
    pdEnd = pd + desc->propCount;

properties: {
    ChCellHeader header;
    memcpy(&header, cage + off, sizeof(header));
    inlineCount = header.aux;
    slots = (const uint32_t *)(cage + off + sizeof(ChObjectCell));
}
    for (; pd != pdEnd; pd++) {
        const uint32_t quotedLen = pd->quotedLen;
        if (__builtin_expect(dst + quotedLen > limit, 0)) {
            f->off = off;
            dst = js_make_room_in(s, dst, (size_t)quotedLen + CH_JSON_PROP_ROOM, frames, base, f);
            if (dst == NULL) return NULL;
            limit = s->buf + s->cap - CH_JSON_PROP_ROOM;
        }
        /* The key comes first, but it counts only when JSON does not leave out the value. */
        const uint8_t *const key = pd->quotedKey;
        memcpy(dst, key, 16u);
        for (uint32_t i = 16u; __builtin_expect(i < quotedLen, 0); i += 16u) memcpy(dst + i, key + i, 16u);
        uint8_t *const at = dst + quotedLen;
        const uint32_t slot = pd->slot;
        if (__builtin_expect(slot < inlineCount, 1)) {
            memcpy(&sv, slots + slot, sizeof(sv));
        } else {
            sv = js_read_overflow_slot(cage, off, slot - inlineCount);
        }
        switch (sv & CH_STAG_MASK) {
            case CH_STAG_SMI:
                dst = js_emit_smi(at, sv);
                break;
            case CH_STAG_STRING: {
                uint8_t *const next = js_emit_short_string(at, cage + (sv & ~7u));
                if (__builtin_expect(next == NULL, 0)) {
                    dst = js_write_string_at(s, at, sv);
                    if (__builtin_expect(js_has_same_room(s, dst, limit), 1)) continue;
                    goto afterProperty;
                }
                dst = next;
                continue;
            }
            case CH_STAG_BOXED_DOUBLE:
                dst = js_emit_boxed_double(at, cage + (sv & ~7u));
                break;
            case CH_STAG_IMMEDIATE:
                if (sv != CH_SV_UNDEFINED && sv != CH_SV_EMPTY) dst = js_emit_immediate(at, sv);
                continue;
            case CH_STAG_HOST_CAP:
                dst = js_emit_immediate(at, CH_SV_NULL);
                continue;
            case CH_STAG_OBJECT: {
                ChCellHeader child;
                memcpy(&child, cage + sv, sizeof(child));
                childOff = sv;
                childDesc = NULL;
                if (__builtin_expect(child.kind == CH_CELL_OBJECT, 1)) childDesc = js_child_desc(s, cage, &pd->child, sv, child.extra);
                if (__builtin_expect(childDesc != NULL || (child.kind == CH_CELL_ARRAY && js_is_plain_array(s, cage, sv, child.flags)), 1)) {
                    dst = at;
                    f->at = pd + 1;
                    f->end = pdEnd;
                    f->desc = desc;
                    f->off = off;
                    goto descend;
                }
            } /* fall through */
            default:
                f->at = pd + 1;
                f->off = off;
                dst = js_write_special_at(s, dst, frames, base, f, sv);
                goto afterProperty;
        }
        *dst++ = ',';
        continue;

    afterProperty:
        f->at = pd + 1;
        f->end = pdEnd;
        f->desc = desc;
        f->off = off;
        goto written;
    }
    dst -= dst[-1] == ',';
    *dst++ = '}';

closed:
    if (f == frames) {
        s->stackCount = base;
        return dst;
    }
    *dst++ = ',';
    f--;
resume:
    off = f->off;
    desc = f->desc;
    if (desc != NULL) {
        pd = (ChJsonPropDesc *)(uintptr_t)f->at;
        pdEnd = (ChJsonPropDesc *)(uintptr_t)f->end;
        goto properties;
    }
    el = (const uint32_t *)f->at;
    elEnd = (const uint32_t *)f->end;
    goto elements;

descend: /* The object or array at `childOff` needs a frame. *f is complete. */
    if (__builtin_expect(f == lastFrame, 0)) {
        dst = js_write_nested_at(s, dst, frames, base, f, childOff, childDesc);
        goto written;
    }
    f++;
    off = childOff;
    desc = childDesc;
    goto open;

written: /* A function wrote a value of the object or the array in *f. */
    if (__builtin_expect(dst == NULL, 0)) return NULL;
    if (__builtin_expect(s->hostCalls != hostCalls, 0)) return js_finish_compact(s, dst, frames, base, f);
    if (__builtin_expect(!js_has_same_room(s, dst, limit), 0)) {
        dst = js_make_room_in(s, dst, CH_JSON_PROP_ROOM, frames, base, f);
        if (dst == NULL) return NULL;
        limit = s->buf + s->cap - CH_JSON_PROP_ROOM;
    }
    goto resume;

openArray: {
    uint32_t len;
    memcpy(&len, cage + off + offsetof(ChCellHeader, extra), sizeof(len));
    *dst++ = '[';
    f->desc = NULL;
    f->off = off;
    f->len = len;
    el = elEnd = (const uint32_t *)cage;
    if (__builtin_expect(len != 0u, 1)) {
        el = js_dense_elements(s, off, len);
        if (__builtin_expect(el == NULL, 0)) {
            f->at = f->end = cage;
            dst = js_write_elements_at(s, dst, frames, base, f, 0u);
            goto written;
        }
        elEnd = el + len;
    }
}

elements:
    for (; el != elEnd; el++) {
        if (__builtin_expect(dst > limit, 0)) {
            dst = js_make_room_in(s, dst, CH_JSON_PROP_ROOM, frames, base, f);
            if (dst == NULL) return NULL;
            limit = s->buf + s->cap - CH_JSON_PROP_ROOM;
        }
        memcpy(&sv, el, sizeof(sv));
        switch (sv & CH_STAG_MASK) {
            case CH_STAG_SMI:
                dst = js_emit_smi(dst, sv);
                break;
            case CH_STAG_STRING: {
                uint8_t *const next = js_emit_short_string(dst, cage + (sv & ~7u));
                if (__builtin_expect(next == NULL, 0)) {
                    dst = js_write_string_at(s, dst, sv);
                    if (__builtin_expect(js_has_same_room(s, dst, limit), 1)) continue;
                    f->at = el + 1;
                    f->end = elEnd;
                    goto written;
                }
                dst = next;
                continue;
            }
            case CH_STAG_BOXED_DOUBLE:
                dst = js_emit_boxed_double(dst, cage + (sv & ~7u));
                break;
            case CH_STAG_IMMEDIATE:
                if (__builtin_expect(sv == CH_SV_EMPTY, 0) && !js_hole_is_undefined(s, off, f->len - (uint32_t)(elEnd - el))) goto otherElements;
                dst = js_emit_immediate(dst, sv);
                continue;
            case CH_STAG_HOST_CAP:
                dst = js_emit_immediate(dst, CH_SV_NULL);
                continue;
            case CH_STAG_OBJECT: {
                ChCellHeader child;
                memcpy(&child, cage + sv, sizeof(child));
                childOff = sv;
                childDesc = NULL;
                if (__builtin_expect(child.kind == CH_CELL_OBJECT, 1)) childDesc = js_child_desc(s, cage, &elementSlot, sv, child.extra);
                if (__builtin_expect(childDesc != NULL || (child.kind == CH_CELL_ARRAY && js_is_plain_array(s, cage, sv, child.flags)), 1)) {
                    f->at = el + 1;
                    f->end = elEnd;
                    goto descend;
                }
                if (s->status != CH_JSON_OK) return NULL;
            } /* fall through */
            default:
            otherElements:
                f->at = f->end = cage;
                dst = js_write_elements_at(s, dst, frames, base, f, f->len - (uint32_t)(elEnd - el));
                goto written;
        }
        *dst++ = ',';
    }
    dst -= dst[-1] == ',';
    *dst++ = ']';
    goto closed;
}

static int js_write_object_desc(JsonStringifier *s, uint64_t objVal, ChJsonShapeDesc *desc) {
    if (__builtin_expect(s->spaceLen == 0, 1)) {
        uint8_t *const end = js_write_compact(s, s->buf + s->len, (uint32_t)objVal, desc);
        if (__builtin_expect(end == NULL, 0)) return 0;
        s->len = (size_t)(end - s->buf);
        return 1;
    }
    if (!js_push_stack(s, objVal)) return 0;
    const int ok = desc->propCount == 0 ? js_puts(s, "{}", 2u) : js_write_props_indented(s, s->stackCount - 1u, desc);
    js_pop_stack(s);
    return ok;
}

static int js_write_typed_array(JsonStringifier *s, uint64_t taVal) {
    const uint8_t *cage = s->vm->cageBase;
    uint32_t taOff = (uint32_t)taVal;
    ChTypedArrayCell ta;
    memcpy(&ta, cage + taOff, sizeof(ta));
    uint32_t len = ta.header.extra;
    if (len == 0 || ta.buffer == 0) return js_puts(s, "{}", 2u);
    ChArrayBufferCell ab;
    memcpy(&ab, cage + ta.buffer, sizeof(ab));
    if ((ab.header.flags & CH_FLAG_DETACHED) || !ab.data) return js_puts(s, "{}", 2u);

    if (!js_putc(s, '{')) return 0;
    s->depth++;
    const uint8_t *base = ab.data + ta.byteOffset;
    for (uint32_t i = 0; i < len; i++) {
        if (i > 0 && !js_putc(s, ',')) { s->depth--; return 0; }
        if (s->spaceLen > 0 && !js_write_indent(s, s->depth)) { s->depth--; return 0; }
        char kbuf[24];
        int kn = snprintf(kbuf, sizeof(kbuf), "\"%u\":", i);
        if (!js_puts(s, kbuf, (size_t)kn)) { s->depth--; return 0; }
        if (s->spaceLen > 0 && !js_putc(s, ' ')) { s->depth--; return 0; }
        if (ta.header.aux == CH_TA_UINT8 || ta.header.aux == CH_TA_UINT8_CLAMPED) {
            if (!js_write_u64(s, (uint64_t)base[i])) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_INT8) {
            if (!js_write_i64(s, (int64_t)(int8_t)base[i])) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_INT16) {
            int16_t v;
            memcpy(&v, base + (size_t)i * 2u, sizeof(v));
            if (!js_write_i64(s, (int64_t)v)) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_UINT16) {
            uint16_t v;
            memcpy(&v, base + (size_t)i * 2u, sizeof(v));
            if (!js_write_u64(s, (uint64_t)v)) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_INT32) {
            int32_t v;
            memcpy(&v, base + (size_t)i * 4u, sizeof(v));
            if (!js_write_i64(s, (int64_t)v)) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_UINT32) {
            uint32_t v;
            memcpy(&v, base + (size_t)i * 4u, sizeof(v));
            if (!js_write_u64(s, (uint64_t)v)) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_FLOAT32) {
            float v;
            memcpy(&v, base + (size_t)i * 4u, sizeof(v));
            if (!js_write_double(s, (double)v)) { s->depth--; return 0; }
        } else if (ta.header.aux == CH_TA_BIGINT64 || ta.header.aux == CH_TA_BIGUINT64) {
            s->depth--;
            js_set_err(s, CH_JSON_ERR_CIRCULAR, "Do not know how to serialize a BigInt");
            return 0;
        } else {
            double v;
            memcpy(&v, base + (size_t)i * 8u, sizeof(v));
            if (!js_write_double(s, v)) { s->depth--; return 0; }
        }
    }
    s->depth--;
    if (s->spaceLen > 0 && !js_write_indent(s, s->depth)) return 0;
    return js_putc(s, '}');
}

/* Writes a value after `toJSON`. js_needs_host is false for it, and JSON does not leave it out. */
static int js_write_value(JsonStringifier *s, uint64_t v) {
    if (v < CH_FIRST_TAG_BITS) {
        return js_write_double(s, ch_u64_to_f64(v));
    }
    if (v == CH_ETAG_NULL)  return js_puts(s, "null", 4u);
    if (v == CH_ETAG_TRUE)  return js_puts(s, "true", 4u);
    if (v == CH_ETAG_FALSE) return js_puts(s, "false", 5u);

    uint64_t ptag = v & CH_PTAG_MASK;
    if (ptag == CH_PTAG_STRING) {
        uint32_t slen = 0;
        uint8_t sflags = 0;
        const uint8_t *bytes = ch_json_str_bytes(s->vm->cageBase, v, &slen, &sflags);
        return js_write_quoted_bytes(s, bytes, slen, (sflags & CH_FLAG_ASCII) ? 1u : 0u);
    }
    if (ptag == CH_PTAG_OBJECT) {
        ChCellHeader hdr;
        memcpy(&hdr, s->vm->cageBase + (uint32_t)v, sizeof(hdr));
        if (hdr.kind == CH_CELL_OBJECT) {
            ChJsonShapeDesc *desc = js_get_shape_desc(s, hdr.extra);
            return desc ? js_write_object_desc(s, v, desc) : 0;
        }
        if (hdr.kind == CH_CELL_ARRAY) return js_write_array(s, v);
        if (hdr.kind == CH_CELL_TYPED_ARRAY) return js_write_typed_array(s, v);
        if (hdr.kind == CH_CELL_HOST_OBJECT) return js_puts(s, "{}", 2u);
    }
    return js_puts(s, "null", 4u);
}

int32_t ch_json_stringify(
    ChVmState *vm,
    uint64_t rootVal,
    const uint8_t *spaceBytes,
    uint32_t spaceLen,
    const ChJsonHostOps *host,
    uint64_t *outVal,
    char *errBuf,
    uint32_t errBufLen,
    uint32_t *outHostCalls
) {
    if (outHostCalls) *outHostCalls = 0u;
    ChJsonCache *cache = ch_json_get_cache(vm);
    if (!cache) return CH_JSON_ERR_OOM;

    JsonStringifier s;
    s.vm = vm;
    s.host = host;
    s.cache = cache;
    uint8_t borrowedStrBuf = 0;
    if (!cache->strBufInUse) {
        cache->strBufInUse = 1;
        borrowedStrBuf = 1;
        cache->dictDescEpoch++; /* an outermost call: see ChJsonCache.dictDescEpoch */
        if (__builtin_expect(cache->dictDescEpoch == 0u, 0)) {
            cache->dictDescEpoch = 1u;
            if (cache->shapeCache) {
                for (uint32_t i = 0; i < CH_JSON_SHAPE_CACHE_CAP; i++) cache->shapeCache[i].useEpoch = 0u;
            }
            if (cache->dictDescs) {
                for (uint32_t i = 0; i < CH_JSON_DICT_DESC_CAP; i++) cache->dictDescs[i].useEpoch = 0u;
            }
        }
        if (cache->strBuf && cache->strBufCap > sizeof(s.inlineBuf)) {
            s.buf = cache->strBuf;
            s.cap = cache->strBufCap;
        } else {
            s.buf = s.inlineBuf;
            s.cap = sizeof(s.inlineBuf);
        }
    } else {
        s.buf = s.inlineBuf;
        s.cap = sizeof(s.inlineBuf);
    }
    s.len = 0;
    s.isAscii = 1;
    s.space = spaceBytes;
    s.spaceLen = spaceLen > 10u ? 10u : spaceLen;
    s.depth = 0;
    s.hostCalls = 0;
    memset(s.cleanProtos, 0, sizeof(s.cleanProtos));
    s.lastCleanProto = s.lastCleanArrayProto = 0;
    s.stackLimit = 0;
    s.stack = s.inlineStack;
    s.stackCount = 0;
    s.stackCap = 64u;
    s.errBuf = errBuf;
    s.errBufLen = errBufLen;
    s.status = CH_JSON_OK;

    if (s.spaceLen > 0) {
        for (uint32_t i = 0; i < s.spaceLen; i++) {
            if (s.space[i] >= 0x80u) { s.isAscii = 0; break; }
        }
    }

    /* Pre-size output buffer for large top-level arrays to avoid repeated reallocs */
    if ((rootVal & CH_PTAG_MASK) == CH_PTAG_OBJECT) {
        ChCellHeader hdr;
        memcpy(&hdr, vm->cageBase + (uint32_t)rootVal, sizeof(hdr));
        if (hdr.kind == CH_CELL_ARRAY && hdr.extra > 64u) {
            size_t est = (size_t)hdr.extra * 192u;
            if (est > (size_t)8u * 1024u * 1024u) est = (size_t)8u * 1024u * 1024u;
            if (est > s.cap) {
                (void)js_buf_grow(&s, est);
            }
        }
    }

    uint64_t *savedRoots = vm->cTempRoots;
    uint32_t savedRootCount = vm->cTempRootCount;
    vm->cTempRoots = s.stack;
    vm->cTempRootCount = 0;

    uint8_t wroteRoot = 0;
    if (s.status == CH_JSON_OK) {
        ChJsonShapeDesc *desc = NULL;
        ChCellHeader hdr = { 0 };
        if ((rootVal & CH_PTAG_MASK) == CH_PTAG_OBJECT) memcpy(&hdr, vm->cageBase + (uint32_t)rootVal, sizeof(hdr));
        if (hdr.kind == CH_CELL_OBJECT) desc = js_plain_object_desc(&s, (uint32_t)rootVal, hdr.extra);
        if (desc) {
            wroteRoot = 1;
            (void)js_write_object_desc(&s, rootVal, desc);
        } else if (hdr.kind == CH_CELL_ARRAY && js_is_plain_array(&s, vm->cageBase, (uint32_t)rootVal, hdr.flags)) {
            wroteRoot = 1;
            (void)js_write_array(&s, rootVal);
        } else if (s.status == CH_JSON_OK) {
            (void)js_write_general(&s, rootVal, 0u, CH_JSON_KEY_EMPTY, NULL, &wroteRoot);
        }
    }

    vm->cTempRoots = savedRoots;
    vm->cTempRootCount = savedRootCount;

    if (s.status == CH_JSON_OK && !wroteRoot) {
        *outVal = CH_ETAG_UNDEFINED;
    } else if (s.status == CH_JSON_OK) {
        uint32_t byteLen = (uint32_t)s.len;
        uint32_t cellBytes = ch_json_align8((uint32_t)sizeof(ChStringInlineCell) + byteLen);
        uint8_t isOld = 0;
        uint32_t off = vm->nurseryPtr;
        if (!vm->gcStress && off + cellBytes <= vm->nurseryEnd && off + cellBytes >= off) {
            vm->nurseryPtr = off + cellBytes;
            isOld = (vm->allocFlags != 0u) ? 1u : 0u;
        } else {
            off = host->allocBytes(vm, cellBytes, &isOld);
            if (!off) s.status = CH_JSON_ERR_OOM;
        }
        if (s.status == CH_JSON_OK) {
            uint8_t flags = (isOld ? CH_FLAG_OLD_GEN : 0u) | (s.isAscii ? CH_FLAG_ASCII : 0u);
            ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, flags, 0, byteLen }, 0, 0 };
            uint8_t *dst = vm->cageBase + off;
            memcpy(dst, &hdr, sizeof(hdr));
            if (byteLen > 0) {
                memcpy(dst + sizeof(ChStringInlineCell), s.buf, byteLen);
            }
            *outVal = CH_PTAG_STRING | (uint64_t)off;
        }
    }

    if (borrowedStrBuf) {
        if (s.buf != s.inlineBuf) {
            if (s.cap <= (size_t)4u * 1024u * 1024u) {
                cache->strBuf = s.buf;
                cache->strBufCap = s.cap;
            } else {
                free(s.buf);
                cache->strBuf = NULL;
                cache->strBufCap = 0;
            }
        }
        cache->strBufInUse = 0;
    } else if (s.buf != s.inlineBuf) {
        free(s.buf);
    }
    if (s.stack != s.inlineStack) free(s.stack);
    if (outHostCalls) *outHostCalls = s.hostCalls;
    return s.status;
}
