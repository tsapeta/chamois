/*
 * Chamois C11 Generational Copying GC (Cheney BFS Scan & Evacuation)
 *
 * Compiled with -O3 -ffp-contract=off -fno-fast-math alongside Dispatch.c.
 * Strict-aliasing clean (uses memcpy for all cross-type cage reads/writes).
 */

// @ref LLP 0002#moving-gc-model -- Stop-the-world generational copying GC (Cheney scan and evacuation)
// @ref LLP 0001#strict-aliasing-and-ubsan -- All cage memory accesses use memcpy to stay UBSan-clean
#include "DispatchABI.h"
#include <string.h>

static inline __attribute__((always_inline)) uint32_t ch_gc_align8(uint32_t n) {
    return (n + 7u) & ~7u;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_cell_size(const uint8_t *raw, ChCellHeader hdr) {
    switch ((uint32_t)hdr.kind) {
        case CH_CELL_BOXED_DOUBLE:
            return ch_gc_align8((uint32_t)sizeof(ChBoxedDoubleCell));
        case CH_CELL_OBJECT:
            return ch_gc_align8((uint32_t)sizeof(ChObjectCell) + (uint32_t)hdr.aux * 4u);
        case CH_CELL_SV_ARRAY:
            return ch_gc_align8((uint32_t)sizeof(ChSmallValueArrayCell) + hdr.extra * 4u);
        case CH_CELL_DOUBLE_ARRAY:
            return ch_gc_align8((uint32_t)sizeof(ChDoubleArrayCell) + hdr.extra * 8u);
        case CH_CELL_ARRAY:
            return ch_gc_align8((uint32_t)sizeof(ChArrayCell));
        case CH_CELL_STRING_INLINE:
            return ch_gc_align8((uint32_t)sizeof(ChStringInlineCell) + hdr.extra);
        case CH_CELL_STRING_EXT:
            return ch_gc_align8((uint32_t)sizeof(ChStringExternalCell));
        case CH_CELL_CLOSURE:
            return ch_gc_align8((uint32_t)sizeof(ChClosureCell) + (uint32_t)hdr.aux * 4u);
        case CH_CELL_UPVAL_CELL:
            return ch_gc_align8((uint32_t)sizeof(ChUpvalCell));
        case CH_CELL_ARRAY_BUFFER:
            if ((hdr.aux & CH_AB_AUX_INLINE) != 0) {
                uint32_t cap = 0;
                memcpy(&cap, raw + offsetof(ChArrayBufferCell, pad), 4u);
                return ch_gc_align8((uint32_t)sizeof(ChArrayBufferCell) + cap);
            }
            return ch_gc_align8((uint32_t)sizeof(ChArrayBufferCell));
        case CH_CELL_TYPED_ARRAY:
            return ch_gc_align8((uint32_t)sizeof(ChTypedArrayCell));
        case CH_CELL_HOST_OBJECT:
            return ch_gc_align8((uint32_t)sizeof(ChHostObjectCell));
        case CH_CELL_NATIVE_FN:
            return ch_gc_align8((uint32_t)sizeof(ChNativeFnCell));
        case CH_CELL_ACCESSOR:
            return ch_gc_align8((uint32_t)sizeof(ChAccessorCell));
        case CH_CELL_BIGINT:
            return ch_gc_align8((uint32_t)sizeof(ChBigIntCell) + hdr.extra * 8u);
        case CH_CELL_SYMBOL:
            return ch_gc_align8((uint32_t)sizeof(ChSymbolCell));
        case CH_CELL_JSI_HOST_OBJ:
            return ch_gc_align8((uint32_t)sizeof(ChJsiHostObjectCell));
        case CH_CELL_NATIVE_STATE:
            return ch_gc_align8((uint32_t)sizeof(ChNativeStateCell));
        case CH_CELL_PROXY:
            return ch_gc_align8((uint32_t)sizeof(ChProxyCell));
        case CH_CELL_DATA_VIEW:
            return ch_gc_align8((uint32_t)sizeof(ChDataViewCell));
        default:
            return 8u;
    }
}

static inline __attribute__((always_inline)) void ch_gc_copy_cell(uint8_t * __restrict dst, const uint8_t * __restrict src, uint32_t size) {
    if (__builtin_expect(size <= 128u, 1)) {
        switch (size) {
            case 16u: memcpy(dst, src, 16u); return;
            case 24u: memcpy(dst, src, 24u); return;
            case 32u: memcpy(dst, src, 32u); return;
            case 40u: memcpy(dst, src, 40u); return;
            case 48u: memcpy(dst, src, 48u); return;
            case 56u: memcpy(dst, src, 56u); return;
            case 64u: memcpy(dst, src, 64u); return;
            case 72u: memcpy(dst, src, 72u); return;
            case 80u: memcpy(dst, src, 80u); return;
            case 96u: memcpy(dst, src, 96u); return;
            default: {
                uint32_t off = 0u;
                while (off + 16u <= size) {
                    memcpy(dst + off, src + off, 16u);
                    off += 16u;
                }
                if (off < size) {
                    memcpy(dst + off, src + off, 8u);
                }
                return;
            }
        }
    }
    memcpy(dst, src, (size_t)size);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_core(ChGcCtx * __restrict ctx, uint32_t off) {
    uint8_t * __restrict base = ctx->base;
    uint8_t *srcRaw = base + off;
    ChCellHeader hdr;
    memcpy(&hdr, srcRaw, sizeof(hdr));
    if ((hdr.flags & CH_FLAG_FORWARDED) != 0) {
        return hdr.extra;
    }

    /* Copy-on-promotion for HostArena external strings */
    if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_STRING_EXT && (hdr.flags & CH_FLAG_HOST_ARENA) != 0, 0)) {
        ChStringExternalCell ext;
        memcpy(&ext, srcRaw, sizeof(ext));
        uint32_t byteLen = ext.header.extra;
        /* The inline copy can be much larger than the 24-byte nursery cell, and many cells can
         * be views of one append buffer. The worst case that the collector reserved does not
         * include these bytes, so the destination grows here when the copy does not fit. The
         * arena is cleared after the GC: a cell that keeps its arena pointer must not survive. */
        // @ref LLP 0002#string-append-buffers -- an arena string leaves the GC inline, or the heap is poisoned
        uint64_t inlineSize64 = ((uint64_t)sizeof(ChStringInlineCell) + (uint64_t)byteLen + 7u) & ~(uint64_t)7u;
        int fits = 1;
        if (__builtin_expect((uint64_t)ctx->dstPtr + inlineSize64 > (uint64_t)ctx->dstEnd, 0)) {
            if (ctx->growDst != NULL) ctx->growDst(ctx->growDstCtx, ctx, inlineSize64);
            if ((uint64_t)ctx->dstPtr + inlineSize64 > (uint64_t)ctx->dstEnd) {
                if (off >= ctx->nurseryStart && off < ctx->nurseryEnd) {
                    ctx->poisoned = 1u;
                    return off;
                }
                /* An old-gen cell has this flag only as the mark of the snapshot writer
                 * (markExternalStringsForSnapshotInlining). Its bytes are not in the arena, so
                 * the cell can stay external: copy it unchanged below. */
                fits = 0;
            }
        }
        if (fits) {
            uint32_t inlineSize = (uint32_t)inlineSize64;
            uint32_t dstOff = ctx->dstPtr;
            ctx->dstPtr += inlineSize;
            uint8_t *dstRaw = base + dstOff;
            ChStringInlineCell ic;
            ic.header.kind = (uint8_t)CH_CELL_STRING_INLINE;
            ic.header.flags = (uint8_t)((hdr.flags & CH_FLAG_ASCII) | CH_FLAG_OLD_GEN);
            ic.header.aux = 0;
            ic.header.extra = byteLen;
            ic.hash = ext.hash;
            ic.pad = 0;
            memcpy(dstRaw, &ic, sizeof(ic));
            if (byteLen > 0 && ext.ptr != NULL) {
                memcpy(dstRaw + sizeof(ChStringInlineCell), ext.ptr, (size_t)byteLen);
            }
            hdr.flags |= CH_FLAG_FORWARDED;
            hdr.extra = dstOff;
            memcpy(srcRaw, &hdr, sizeof(hdr));
            return dstOff;
        }
    }

    uint32_t size = ch_gc_cell_size(srcRaw, hdr);
    if (__builtin_expect(ctx->dstPtr + size > ctx->dstEnd, 0)) {
        ctx->poisoned = 1u;
        return off;
    }
    uint32_t dstOff = ctx->dstPtr;
    ctx->dstPtr += size;
    uint8_t *dstRaw = base + dstOff;
    ch_gc_copy_cell(dstRaw, srcRaw, size);

    ChCellHeader dstHdr = hdr;
    dstHdr.flags = (uint8_t)((dstHdr.flags & ~(CH_FLAG_REMEMBERED | CH_FLAG_FORWARDED)) | CH_FLAG_OLD_GEN);
    memcpy(dstRaw, &dstHdr, sizeof(dstHdr));

    if (__builtin_expect((uint32_t)dstHdr.kind == CH_CELL_ARRAY_BUFFER &&
                         (dstHdr.aux & CH_AB_AUX_INLINE) != 0 &&
                         (dstHdr.flags & CH_FLAG_DETACHED) == 0, 0)) {
        uint8_t *inlineData = dstRaw + sizeof(ChArrayBufferCell);
        memcpy(dstRaw + offsetof(ChArrayBufferCell, data), &inlineData, sizeof(inlineData));
    }

    hdr.flags |= CH_FLAG_FORWARDED;
    hdr.extra = dstOff;
    memcpy(srcRaw, &hdr, sizeof(hdr));
    return dstOff;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_minor(ChGcCtx * __restrict ctx, uint32_t off) {
    uint32_t nStart = ctx->nurseryStart;
    uint32_t nLen = ctx->nurseryEnd - nStart;
    if ((uint32_t)(off - nStart) >= nLen) {
        return off;
    }
    return ch_gc_evacuate_core(ctx, off);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_major(ChGcCtx * __restrict ctx, uint32_t off) {
    if (off == 0) return 0;
    uint32_t toStart = ctx->dstStart;
    uint32_t toLen = ctx->dstEnd - toStart;
    if ((uint32_t)(off - toStart) < toLen) {
        return off;
    }
    return ch_gc_evacuate_core(ctx, off);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_sv_minor(ChGcCtx * __restrict ctx, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (((0x37u >> tag) & 1u) == 0) return sv;
    uint32_t off = sv & ~CH_STAG_MASK;
    uint32_t nStart = ctx->nurseryStart;
    if ((uint32_t)(off - nStart) >= (ctx->nurseryEnd - nStart)) return sv;
    return ch_gc_evacuate_core(ctx, off) | tag;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_sv_major(ChGcCtx * __restrict ctx, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (((0x37u >> tag) & 1u) == 0) return sv;
    uint32_t off = sv & ~CH_STAG_MASK;
    if (off == 0) return sv;
    uint32_t toStart = ctx->dstStart;
    if ((uint32_t)(off - toStart) < (ctx->dstEnd - toStart)) return sv;
    return ch_gc_evacuate_core(ctx, off) | tag;
}

#define CH_GC_SCAN_CELL_BODY(EVAC_PTR, EVAC_SV)                                                \
    do {                                                                                       \
        switch ((uint32_t)hdr.kind) {                                                          \
            case CH_CELL_OBJECT: {                                                             \
                uint32_t ov = 0, pr = 0;                                                       \
                if (__builtin_expect(hdr.extra >= CH_SHAPE_DICT_BASE, 0) &&                    \
                    ctx->dictShapeSeen != NULL && CH_SHAPE_IS_DICT(hdr.extra)) {               \
                    ctx->dictShapeSeen(ctx->dictShapeSeenCtx, hdr.extra);                      \
                }                                                                              \
                memcpy(&ov, raw + offsetof(ChObjectCell, overflow), 4u);                       \
                memcpy(&pr, raw + offsetof(ChObjectCell, proto), 4u);                          \
                if (ov != 0) {                                                                 \
                    uint32_t nov = EVAC_PTR(ctx, ov);                                          \
                    if (nov != ov) memcpy(raw + offsetof(ChObjectCell, overflow), &nov, 4u);   \
                }                                                                              \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChObjectCell, proto), &npr, 4u);      \
                }                                                                              \
                uint32_t cap = (uint32_t)hdr.aux;                                              \
                uint8_t *slotBase = raw + sizeof(ChObjectCell);                                \
                for (uint32_t i = 0; i < cap; i++) {                                           \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);                                \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);                \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_SV_ARRAY: {                                                           \
                uint32_t pad = 0;                                                              \
                memcpy(&pad, raw + offsetof(ChSmallValueArrayCell, pad), 4u);                  \
                if (__builtin_expect(pad != 0, 0)) {                                           \
                    uint32_t npad = EVAC_PTR(ctx, pad);                                        \
                    if (npad != pad) memcpy(raw + offsetof(ChSmallValueArrayCell, pad), &npad, 4u); \
                }                                                                              \
                uint32_t count = 0;                                                            \
                memcpy(&count, raw + offsetof(ChSmallValueArrayCell, len), 4u);                \
                uint8_t *slotBase = raw + sizeof(ChSmallValueArrayCell);                       \
                for (uint32_t i = 0; i < count; i++) {                                         \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);                                \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);                \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_DOUBLE_ARRAY: {                                                       \
                uint32_t pad = 0;                                                              \
                memcpy(&pad, raw + offsetof(ChDoubleArrayCell, pad), 4u);                      \
                if (__builtin_expect(pad != 0, 0)) {                                           \
                    uint32_t npad = EVAC_PTR(ctx, pad);                                        \
                    if (npad != pad) memcpy(raw + offsetof(ChDoubleArrayCell, pad), &npad, 4u); \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_ARRAY: {                                                              \
                uint32_t st = 0, pr = 0;                                                       \
                memcpy(&st, raw + offsetof(ChArrayCell, storage), 4u);                         \
                memcpy(&pr, raw + offsetof(ChArrayCell, proto), 4u);                           \
                if (st != 0) {                                                                 \
                    uint32_t nst = EVAC_PTR(ctx, st);                                          \
                    if (nst != st) memcpy(raw + offsetof(ChArrayCell, storage), &nst, 4u);     \
                }                                                                              \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChArrayCell, proto), &npr, 4u);       \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_CLOSURE: {                                                            \
                uint32_t ev = 0, pd = 0;                                                       \
                memcpy(&ev, raw + offsetof(ChClosureCell, env), 4u);                           \
                memcpy(&pd, raw + offsetof(ChClosureCell, pad), 4u);                           \
                if (ev != 0) {                                                                 \
                    uint32_t nev = EVAC_PTR(ctx, ev);                                          \
                    if (nev != ev) memcpy(raw + offsetof(ChClosureCell, env), &nev, 4u);       \
                }                                                                              \
                if (pd != 0) {                                                                 \
                    uint32_t npd = EVAC_PTR(ctx, pd);                                          \
                    if (npd != pd) memcpy(raw + offsetof(ChClosureCell, pad), &npd, 4u);       \
                }                                                                              \
                uint32_t ucnt = (uint32_t)hdr.aux;                                             \
                uint8_t *slotBase = raw + sizeof(ChClosureCell);                               \
                for (uint32_t i = 0; i < ucnt; i++) {                                          \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);                                \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);                \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_UPVAL_CELL: {                                                         \
                uint32_t sv = 0;                                                               \
                memcpy(&sv, raw + offsetof(ChUpvalCell, slot), 4u);                            \
                uint32_t nsv = EVAC_SV(ctx, sv);                                               \
                if (nsv != sv) memcpy(raw + offsetof(ChUpvalCell, slot), &nsv, 4u);            \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_TYPED_ARRAY: {                                                        \
                uint32_t buf = 0;                                                              \
                memcpy(&buf, raw + offsetof(ChTypedArrayCell, buffer), 4u);                    \
                if (buf != 0) {                                                                \
                    uint32_t nbuf = EVAC_PTR(ctx, buf);                                        \
                    if (nbuf != buf) memcpy(raw + offsetof(ChTypedArrayCell, buffer), &nbuf, 4u); \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_HOST_OBJECT: {                                                        \
                uint32_t pr = 0, ex = 0;                                                       \
                memcpy(&pr, raw + offsetof(ChHostObjectCell, proto), 4u);                      \
                memcpy(&ex, raw + offsetof(ChHostObjectCell, expando), 4u);                    \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChHostObjectCell, proto), &npr, 4u);  \
                }                                                                              \
                if (ex != 0) {                                                                 \
                    uint32_t nex = EVAC_PTR(ctx, ex);                                          \
                    if (nex != ex) memcpy(raw + offsetof(ChHostObjectCell, expando), &nex, 4u);\
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_NATIVE_FN: {                                                          \
                uint32_t hid = 0, pr = 0;                                                      \
                memcpy(&hid, raw + offsetof(ChNativeFnCell, hostId), 4u);                      \
                memcpy(&pr, raw + offsetof(ChNativeFnCell, proto), 4u);                        \
                if (hid != 0) {                                                                \
                    uint32_t nhid = EVAC_PTR(ctx, hid);                                        \
                    if (nhid != hid) memcpy(raw + offsetof(ChNativeFnCell, hostId), &nhid, 4u);\
                }                                                                              \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChNativeFnCell, proto), &npr, 4u);    \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_ACCESSOR: {                                                           \
                if ((hdr.aux & CH_ACC_AUX_JS_GETTER) != 0) {                                   \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, raw + offsetof(ChAccessorCell, getterFnId), 4u);               \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(raw + offsetof(ChAccessorCell, getterFnId), &nsv, 4u); \
                }                                                                              \
                if ((hdr.aux & CH_ACC_AUX_JS_SETTER) != 0) {                                   \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, raw + offsetof(ChAccessorCell, setterFnId), 4u);               \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(raw + offsetof(ChAccessorCell, setterFnId), &nsv, 4u); \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_SYMBOL: {                                                             \
                uint32_t desc = 0;                                                             \
                memcpy(&desc, raw + offsetof(ChSymbolCell, descOff), 4u);                      \
                if (desc != 0) {                                                               \
                    uint32_t ndesc = EVAC_PTR(ctx, desc);                                      \
                    if (ndesc != desc) memcpy(raw + offsetof(ChSymbolCell, descOff), &ndesc, 4u); \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_JSI_HOST_OBJ: {                                                       \
                uint32_t pr = 0;                                                               \
                memcpy(&pr, raw + offsetof(ChJsiHostObjectCell, proto), 4u);                   \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChJsiHostObjectCell, proto), &npr, 4u); \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_PROXY: {                                                              \
                uint32_t tg = 0, hd = 0;                                                       \
                memcpy(&tg, raw + offsetof(ChProxyCell, target), 4u);                          \
                memcpy(&hd, raw + offsetof(ChProxyCell, handler), 4u);                         \
                if (tg != 0) {                                                                 \
                    uint32_t ntg = EVAC_PTR(ctx, tg);                                          \
                    if (ntg != tg) memcpy(raw + offsetof(ChProxyCell, target), &ntg, 4u);      \
                }                                                                              \
                if (hd != 0) {                                                                 \
                    uint32_t nhd = EVAC_PTR(ctx, hd);                                          \
                    if (nhd != hd) memcpy(raw + offsetof(ChProxyCell, handler), &nhd, 4u);     \
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            case CH_CELL_DATA_VIEW: {                                                          \
                uint32_t buf = 0;                                                              \
                memcpy(&buf, raw + offsetof(ChDataViewCell, buffer), 4u);                      \
                if (buf != 0) {                                                                \
                    uint32_t nbuf = EVAC_PTR(ctx, buf);                                        \
                    if (nbuf != buf) memcpy(raw + offsetof(ChDataViewCell, buffer), &nbuf, 4u);\
                }                                                                              \
                break;                                                                         \
            }                                                                                  \
            default:                                                                           \
                break;                                                                         \
        }                                                                                      \
    } while (0)

uint32_t ch_gc_evacuate_ptr(ChGcCtx *ctx, uint32_t off) {
    if (ctx->isMajor) {
        return ch_gc_evacuate_major(ctx, off);
    }
    return ch_gc_evacuate_minor(ctx, off);
}

uint64_t ch_gc_evacuate_val(ChGcCtx *ctx, uint64_t val) {
    if (val < CH_FIRST_PTR_BITS) return val;
    uint32_t off = (uint32_t)val;
    if (off == 0) return val;
    uint32_t noff = ctx->isMajor ? ch_gc_evacuate_major(ctx, off) : ch_gc_evacuate_minor(ctx, off);
    return (val & 0xffffffff00000000ULL) | (uint64_t)noff;
}

void ch_gc_evacuate_val_slice(ChGcCtx *ctx, uint64_t *vals, uint32_t count) {
    if (ctx->isMajor) {
        for (uint32_t i = 0; i < count; i++) {
            uint64_t v = vals[i];
            if (v >= CH_FIRST_PTR_BITS) {
                uint32_t off = (uint32_t)v;
                if (off != 0) {
                    uint32_t noff = ch_gc_evacuate_major(ctx, off);
                    if (noff != off) vals[i] = (v & 0xffffffff00000000ULL) | (uint64_t)noff;
                }
            }
        }
    } else {
        uint32_t nStart = ctx->nurseryStart;
        uint32_t nLen = ctx->nurseryEnd - nStart;
        for (uint32_t i = 0; i < count; i++) {
            uint64_t v = vals[i];
            if (v >= CH_FIRST_PTR_BITS) {
                uint32_t off = (uint32_t)v;
                if ((uint32_t)(off - nStart) < nLen) {
                    uint32_t noff = ch_gc_evacuate_core(ctx, off);
                    vals[i] = (v & 0xffffffff00000000ULL) | (uint64_t)noff;
                }
            }
        }
    }
}

void ch_gc_evacuate_frames(
    ChGcCtx *ctx,
    ChCallFrame *frameStack,
    ChCallFrame *topFp,
    const ChFuncMeta *funcMeta
) {
    if (topFp == NULL || frameStack == NULL) return;
    ChCallFrame *cur = frameStack;
    uint64_t *prevRegsEnd = NULL;
    while (cur <= topFp) {
        if (cur->closure != 0) {
            cur->closure = ctx->isMajor
                ? ch_gc_evacuate_major(ctx, cur->closure)
                : ch_gc_evacuate_minor(ctx, cur->closure);
        }
        cur->thisVal = ch_gc_evacuate_val(ctx, cur->thisVal);
        cur->newTarget = ch_gc_evacuate_val(ctx, cur->newTarget);

        uint32_t numRegs = funcMeta[cur->fnId].numRegs;
        uint64_t *rBase = cur->regs;
        if (rBase != NULL) {
            uint64_t *argBase = (uint64_t *)cur->argPtr;
            if (argBase != NULL && argBase < rBase && (prevRegsEnd == NULL || argBase >= prevRegsEnd)) {
                ch_gc_evacuate_val_slice(ctx, argBase, cur->argc);
            }
            ch_gc_evacuate_val_slice(ctx, rBase, numRegs);
            prevRegsEnd = rBase + numRegs;
        }
        cur++;
    }
}

void ch_gc_minor_scan_remembered(ChGcCtx *ctx, const uint32_t *remembered, uint32_t count) {
    uint8_t *base = ctx->base;
    for (uint32_t r = 0; r < count; r++) {
        uint32_t oldOff = remembered[r];
        uint8_t *raw = base + oldOff;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        hdr.flags &= (uint8_t)~CH_FLAG_REMEMBERED;
        memcpy(raw, &hdr, sizeof(hdr));
        CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor, ch_gc_evacuate_sv_minor);
    }
}

uint32_t ch_gc_cheney_scan(ChGcCtx *ctx, uint32_t scanPtr) {
    uint8_t *base = ctx->base;
    if (ctx->isMajor) {
        while (scanPtr < ctx->dstPtr) {
            __builtin_prefetch(base + scanPtr + 256u, 0, 1);
            uint8_t *raw = base + scanPtr;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            uint32_t size = ch_gc_cell_size(raw, hdr);
            CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_major, ch_gc_evacuate_sv_major);
            scanPtr += size;
        }
    } else {
        while (scanPtr < ctx->dstPtr) {
            __builtin_prefetch(base + scanPtr + 256u, 0, 1);
            uint8_t *raw = base + scanPtr;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            uint32_t size = ch_gc_cell_size(raw, hdr);
            CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor, ch_gc_evacuate_sv_minor);
            scanPtr += size;
        }
    }
    return scanPtr;
}
