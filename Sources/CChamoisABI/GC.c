/*
 * Chamois C11 Generational Copying & Incremental Tri-Color Mark-Sweep GC
 *
 * Compiled with -O3 -ffp-contract=off -fno-fast-math alongside Dispatch.c.
 * Strict-aliasing clean (uses memcpy for all cross-type cage reads/writes).
 */

// @ref LLP 0002#moving-gc-model -- Generational copying nursery + incremental mark-sweep and compacting old gen
// @ref LLP 0001#strict-aliasing-and-ubsan -- All cage memory accesses use memcpy to stay UBSan-clean
#include "include/ShapeStore.h"
#include <stdlib.h>
#include <string.h>

static inline __attribute__((always_inline)) uint32_t ch_gc_align8(uint32_t n) {
    return (n + 7u) & ~7u;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_cell_size(const uint8_t *raw, ChCellHeader hdr) {
    switch ((uint32_t)hdr.kind) {
        case CH_CELL_FREE:
            return hdr.extra >= 8u ? hdr.extra : 8u;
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

/* -------------------------------------------------------------------------
 * Segregated Free Lists (CH_CELL_FREE)
 * ------------------------------------------------------------------------- */

static inline __attribute__((always_inline)) uint32_t ch_gc_free_class(uint32_t size) {
    if (size <= 128u) {
        return size <= 16u ? 0u : ((size - 16u) >> 3);
    }
    if (size < 256u) return 15u;
    uint32_t bit = 31u - (uint32_t)__builtin_clz(size); /* >= 8 */
    uint32_t cls = 16u + (bit - 8u);
    return cls < (CH_GC_NUM_FREE_CLASSES - 1u) ? cls : (CH_GC_NUM_FREE_CLASSES - 1u);
}

static inline __attribute__((always_inline)) void ch_gc_free_stamp_and_push(
    uint8_t *base,
    uint32_t off,
    uint32_t spanBytes,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes
) {
    if (spanBytes == 0u) return;
    ChCellHeader freeHdr = { (uint8_t)CH_CELL_FREE, (uint8_t)CH_FLAG_OLD_GEN, 0u, spanBytes };
    memcpy(base + off, &freeHdr, sizeof(freeHdr));
    if (spanBytes >= 16u) {
        uint32_t cls = ch_gc_free_class(spanBytes);
        uint32_t prevHead = freeListHeads[cls];
        memcpy(base + off + sizeof(ChCellHeader), &prevHead, 4u);
        freeListHeads[cls] = off;
        *freeListMask |= (1u << cls);
        *freeListBytes += (uint64_t)spanBytes;
    }
}

static inline __attribute__((always_inline)) uint32_t ch_gc_free_pop_head(
    uint8_t *base,
    uint32_t cls,
    uint32_t mask,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *outBlockSize
) {
    uint32_t blkOff = freeListHeads[cls];
    ChCellHeader hdr;
    memcpy(&hdr, base + blkOff, sizeof(hdr));
    uint32_t nextOff = 0u;
    memcpy(&nextOff, base + blkOff + sizeof(ChCellHeader), 4u);
    freeListHeads[cls] = nextOff;
    if (nextOff == 0u) *freeListMask = mask & ~(1u << cls);
    *freeListBytes -= (uint64_t)hdr.extra;
    *outBlockSize = hdr.extra;
    return blkOff;
}

/* Pops a free block of at least `minSize` bytes.
 * When `preferLarge` is nonzero (minor-GC LAB refill), prefers 1..64 KiB LABs (largest first),
 * then >= 64 KiB spans (smallest first to keep multi-MiB spans intact), then 256..1023 B blocks
 * (largest first), and only falls down to small exact-fit blocks when no larger LAB exists.
 * When `preferLarge == 2`, only returns blocks >= max(minSize, 1024) so lazy sweep can uncover
 * fresh large LABs before draining tiny leftover fragments. */
static uint32_t ch_gc_free_pop(
    uint8_t *base,
    uint32_t minSize,
    int preferLarge,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *outBlockSize
) {
    uint32_t mask = *freeListMask;
    if (mask == 0u) return 0u;
    uint32_t minCls = ch_gc_free_class(minSize);

    if (preferLarge) {
        /* 1. Medium-large LABs (1 KiB ..< 64 KiB, classes 18..23): largest first. */
        if (minSize <= 4096u) {
            uint32_t medMask = mask & 0x00FC0000u;
            if (medMask != 0u) {
                uint32_t highCls = 31u - (uint32_t)__builtin_clz(medMask);
                if (highCls > minCls) {
                    return ch_gc_free_pop_head(base, highCls, mask, freeListHeads, freeListMask, freeListBytes, outBlockSize);
                }
            }
        }
        /* 2. Large coalesced spans (>= 64 KiB, classes 24..31): smallest fitting class first
         *    so multi-MiB blocks stay intact while minor GC still gets >= 64 KiB bump LABs. */
        uint32_t minLargeCls = (minCls + 1u > 24u) ? (minCls + 1u) : 24u;
        if (minLargeCls < CH_GC_NUM_FREE_CLASSES) {
            uint32_t largeMask = mask & (~0u << minLargeCls);
            if (largeMask != 0u) {
                uint32_t cls = (uint32_t)__builtin_ctz(largeMask);
                return ch_gc_free_pop_head(base, cls, mask, freeListHeads, freeListMask, freeListBytes, outBlockSize);
            }
        }
        if (preferLarge == 2 && minSize < 1024u) {
            return 0u;
        }
        /* 3. Sub-KiB LABs (128 B ..< 1 KiB, classes 15..17): largest first before tiny slots. */
        if (minSize <= 512u) {
            uint32_t subMask = mask & 0x00038000u;
            if (subMask != 0u) {
                uint32_t highCls = 31u - (uint32_t)__builtin_clz(subMask);
                if (highCls > minCls) {
                    return ch_gc_free_pop_head(base, highCls, mask, freeListHeads, freeListMask, freeListBytes, outBlockSize);
                }
            }
        }
    }

    /* Check minCls itself first: exact fit for classes 0..14 (16..128 B), bounded probe for range classes. */
    if ((mask & (1u << minCls)) != 0u) {
        if (minCls <= 14u) {
            return ch_gc_free_pop_head(base, minCls, mask, freeListHeads, freeListMask, freeListBytes, outBlockSize);
        }
        uint32_t prevOff = 0u;
        uint32_t curOff = freeListHeads[minCls];
        for (uint32_t steps = 0u; curOff != 0u && steps < 8u; steps++) {
            ChCellHeader hdr;
            memcpy(&hdr, base + curOff, sizeof(hdr));
            uint32_t nextOff = 0u;
            memcpy(&nextOff, base + curOff + sizeof(ChCellHeader), 4u);
            if (hdr.extra >= minSize) {
                if (prevOff == 0u) {
                    freeListHeads[minCls] = nextOff;
                    if (nextOff == 0u) *freeListMask = mask & ~(1u << minCls);
                } else {
                    memcpy(base + prevOff + sizeof(ChCellHeader), &nextOff, 4u);
                }
                *freeListBytes -= (uint64_t)hdr.extra;
                *outBlockSize = hdr.extra;
                return curOff;
            }
            prevOff = curOff;
            curOff = nextOff;
        }
    }

    /* Any block in a class strictly above minCls is guaranteed >= minSize. */
    if (minCls + 1u < CH_GC_NUM_FREE_CLASSES) {
        uint32_t upperMask = mask & (~0u << (minCls + 1u));
        if (upperMask != 0u) {
            uint32_t cls = (uint32_t)__builtin_ctz(upperMask);
            return ch_gc_free_pop_head(base, cls, mask, freeListHeads, freeListMask, freeListBytes, outBlockSize);
        }
    }

    return 0u;
}

uint32_t ch_gc_free_list_alloc(
    uint8_t *base,
    uint32_t size,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes
) {
    uint32_t blkSize = 0u;
    uint32_t blkOff = ch_gc_free_pop(base, size, 0, freeListHeads, freeListMask, freeListBytes, &blkSize);
    if (blkOff == 0u) return 0u;
    uint32_t rem = blkSize - size;
    if (rem > 0u) {
        ch_gc_free_stamp_and_push(base, blkOff + size, rem, freeListHeads, freeListMask, freeListBytes);
    }
    return blkOff;
}

uint32_t ch_gc_free_list_pop_window(
    uint8_t *base,
    uint32_t minSize,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *outBlockSize
) {
    return ch_gc_free_pop(base, minSize, 1, freeListHeads, freeListMask, freeListBytes, outBlockSize);
}

void ch_gc_free_list_return_span(
    uint8_t *base,
    uint32_t off,
    uint32_t spanBytes,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes
) {
    ch_gc_free_stamp_and_push(base, off, spanBytes, freeListHeads, freeListMask, freeListBytes);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_cell_size_fast(const uint8_t *raw, ChCellHeader hdr) {
    uint32_t k = (uint32_t)hdr.kind;
    if (__builtin_expect(k == CH_CELL_OBJECT, 1)) {
        return ch_gc_align8((uint32_t)sizeof(ChObjectCell) + (uint32_t)hdr.aux * 4u);
    }
    if (k == CH_CELL_STRING_INLINE) {
        return ch_gc_align8((uint32_t)sizeof(ChStringInlineCell) + hdr.extra);
    }
    if (k == CH_CELL_SV_ARRAY) {
        return ch_gc_align8((uint32_t)sizeof(ChSmallValueArrayCell) + hdr.extra * 4u);
    }
    if (k == CH_CELL_ARRAY || k == CH_CELL_BOXED_DOUBLE) {
        return 16u;
    }
    if (k == CH_CELL_DOUBLE_ARRAY) {
        return ch_gc_align8((uint32_t)sizeof(ChDoubleArrayCell) + hdr.extra * 8u);
    }
    return ch_gc_cell_size(raw, hdr);
}

void ch_gc_stamp_old_gen(uint8_t *base, uint32_t start, uint32_t end) {
    uint32_t cur = start;
    while (cur < end) {
        uint8_t *raw = base + cur;
        __builtin_prefetch(raw + 256u, 1, 1);
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        uint32_t sz = ch_gc_cell_size_fast(raw, hdr);
        if ((hdr.flags & (uint8_t)CH_FLAG_OLD_GEN) == 0u) {
            raw[offsetof(ChCellHeader, flags)] = (uint8_t)(hdr.flags | (uint8_t)CH_FLAG_OLD_GEN);
        }
        cur += sz;
    }
}

/* -------------------------------------------------------------------------
 * Incremental Tri-Color Marking Helpers
 * ------------------------------------------------------------------------- */

static inline __attribute__((always_inline)) void ch_gc_mark_black_allocated(ChGcCtx * __restrict ctx, uint32_t off, uint32_t size) {
    uint32_t rel = off - ctx->markBase;
    if (__builtin_expect(rel < ctx->markSpan, 1)) {
        uint32_t gran = rel >> 3;
        uint32_t wordIdx = gran >> 6;
        uint64_t mask = 1ULL << (gran & 63u);
        uint64_t word = ctx->markBitmap[wordIdx];
        if ((word & mask) == 0ULL) {
            ctx->markBitmap[wordIdx] = word | mask;
            ctx->markedBytes += (uint64_t)size;
        }
    }
}

static inline __attribute__((always_inline)) void ch_gc_mark_gray(ChGcCtx * __restrict ctx, uint32_t off) {
    uint32_t rel = off - ctx->markBase;
    if (__builtin_expect(rel >= ctx->markSpan, 0)) return;
    uint32_t gran = rel >> 3;
    uint32_t wordIdx = gran >> 6;
    uint64_t mask = 1ULL << (gran & 63u);
    uint64_t word = ctx->markBitmap[wordIdx];
    if ((word & mask) != 0ULL) return;
    ctx->markBitmap[wordIdx] = word | mask;

    if (__builtin_expect(ctx->markStackCount >= ctx->markStackCap, 0)) {
        if (ctx->growMarkStack != NULL) {
            ctx->growMarkStack(ctx->growMarkStackCtx, ctx);
        }
        if (ctx->markStackCount >= ctx->markStackCap) {
            ctx->poisoned = 1u;
            return;
        }
    }
    ctx->markStack[ctx->markStackCount++] = off;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_mark_ptr_noop(ChGcCtx * __restrict ctx, uint32_t off) {
    ch_gc_mark_gray(ctx, off);
    return off;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_mark_sv_noop(ChGcCtx * __restrict ctx, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (((0x37u >> tag) & 1u) != 0u) {
        uint32_t off = sv & ~CH_STAG_MASK;
        if (off != 0u) {
            if (tag == CH_STAG_BOXED_DOUBLE || tag == CH_STAG_STRING) {
                /* Boxed doubles and strings contain zero heap pointers: mark black in the
                 * bitmap without pushing to markStack or reading the cell from DRAM.
                 * 16u is the exact size of ChBoxedDoubleCell and a strict lower bound for
                 * ChStringInlineCell/ChStringExternalCell; sweep computes exact live bytes. */
                ch_gc_mark_black_allocated(ctx, off, 16u);
            } else {
                ch_gc_mark_gray(ctx, off);
            }
        }
    }
    return sv;
}

/* -------------------------------------------------------------------------
 * DFS Evacuation Worklist & Free-List LAB Refill (Minor GC)
 * ------------------------------------------------------------------------- */

/* Non-leaf cell kinds (can contain cage pointers):
 * OBJECT(2), SV_ARRAY(3), DOUBLE_ARRAY(4), ARRAY(5), CLOSURE(8), UPVAL_CELL(9),
 * TYPED_ARRAY(11), HOST_OBJECT(12), NATIVE_FN(13), ACCESSOR(14), SYMBOL(16),
 * JSI_HOST_OBJ(17), PROXY(19), DATA_VIEW(20). */
#define CH_GC_SCANNABLE_KIND_MASK 0x001B7B3Cu

static inline __attribute__((always_inline)) void ch_gc_push_evac(ChGcCtx * __restrict ctx, uint32_t off) {
    if (__builtin_expect(ctx->evacStackCount >= ctx->evacStackCap, 0)) {
        if (ctx->growEvacStack != NULL) {
            ctx->growEvacStack(ctx->growEvacStackCtx, ctx);
        }
        if (ctx->evacStackCount >= ctx->evacStackCap) {
            ctx->poisoned = 1u;
            return;
        }
    }
    ctx->evacStack[ctx->evacStackCount++] = off;
}

static uint32_t ch_gc_sweep_slice_core(
    uint8_t *base,
    uint32_t cursor,
    uint32_t sweepEnd,
    uint32_t byteBudget,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *oldPtrInOut,
    uint64_t *sweptLiveBytesInOut,
    uint32_t *scannedOut
);

static int ch_gc_refill_lab(ChGcCtx * __restrict ctx, uint32_t neededSize, int allowGrowDst) {
    /* Close the active LAB */
    if (ctx->curLabIsFrontier != 0u) {
        ctx->frontierPtr = ctx->dstPtr;
    } else {
        uint32_t rem = ctx->dstEnd - ctx->dstPtr;
        if (rem > 0u) {
            ch_gc_free_stamp_and_push(
                ctx->base, ctx->dstPtr, rem,
                ctx->freeListHeads, &ctx->freeListMask, &ctx->freeListBytes
            );
        }
    }
    ctx->labRefills++;

    uint32_t frontierAvail = (ctx->frontierEnd > ctx->frontierPtr) ? (ctx->frontierEnd - ctx->frontierPtr) : 0u;

    /* 1. Try reusing a free-list block (large LABs first, then best-fit). While lazy sweep is
     *    active with remaining per-pause sweepBudget, uncover fresh >= 1 KiB blocks from
     *    [sweepCursor ..< sweepEnd) before draining tiny leftover fragments.
     *    Once labRefills exceeds 1024 and the bump frontier still has ample reserve (>= 8 MiB),
     *    avoid chasing thousands of tiny (< 1 KiB) fragments one object at a time. */
    if (ctx->freeListHeads != NULL) {
        const int avoidTiny = (ctx->labRefills >= 1024u && frontierAvail >= (8u * 1024u * 1024u) && neededSize <= frontierAvail) ? 1 : 0;
        for (int attempt = 0; attempt < 2; attempt++) {
            int lazyActive = (ctx->sweepCursor < ctx->sweepEnd && ctx->markBitmap != NULL && ctx->sweepBudget > 0u);
            if (ctx->freeListMask != 0u) {
                uint32_t blkSize = 0u;
                uint32_t blkOff = ch_gc_free_pop(
                    ctx->base, neededSize, (lazyActive || avoidTiny) ? 2 : 1,
                    ctx->freeListHeads, &ctx->freeListMask, &ctx->freeListBytes,
                    &blkSize
                );
                if (blkOff != 0u) {
                    ctx->curLabStart = blkOff;
                    ctx->dstPtr = blkOff;
                    ctx->dstEnd = blkOff + blkSize;
                    ctx->curLabIsFrontier = 0u;
                    return 1;
                }
            }
            if (lazyActive) {
                uint32_t noShrink = 0u;
                uint32_t targetStep = neededSize > (512u * 1024u) ? neededSize : (512u * 1024u);
                uint32_t stepBudget = targetStep < ctx->sweepBudget ? targetStep : ctx->sweepBudget;
                uint32_t scanned = 0u;
                ctx->sweepCursor = ch_gc_sweep_slice_core(
                    ctx->base,
                    ctx->sweepCursor,
                    ctx->sweepEnd,
                    stepBudget,
                    ctx->markBitmap,
                    ctx->markBase,
                    ctx->freeListHeads,
                    &ctx->freeListMask,
                    &ctx->freeListBytes,
                    &noShrink,
                    &ctx->sweptLiveBytes,
                    &scanned
                );
                ctx->sweepBudget = scanned < ctx->sweepBudget ? (ctx->sweepBudget - scanned) : 0u;
            } else {
                break;
            }
        }
        if (ctx->freeListMask != 0u && !avoidTiny) {
            uint32_t blkSize = 0u;
            uint32_t blkOff = ch_gc_free_pop(
                ctx->base, neededSize, 1,
                ctx->freeListHeads, &ctx->freeListMask, &ctx->freeListBytes,
                &blkSize
            );
            if (blkOff != 0u) {
                ctx->curLabStart = blkOff;
                ctx->dstPtr = blkOff;
                ctx->dstEnd = blkOff + blkSize;
                ctx->curLabIsFrontier = 0u;
                return 1;
            }
        }
    }

    /* 2. Switch to the contiguous bump frontier. */
    if (neededSize <= frontierAvail) {
        uint32_t start = ctx->frontierPtr;
        ctx->curLabStart = start;
        ctx->dstPtr = start;
        ctx->dstEnd = ctx->frontierEnd;
        ctx->curLabIsFrontier = 1u;
        return 1;
    }

    /* 3. For host-arena string inline expansion, ask Swift to extend the bump frontier. */
    if (allowGrowDst && ctx->growDst != NULL) {
        ctx->growDst(ctx->growDstCtx, ctx, (uint64_t)neededSize);
        if (neededSize <= ctx->frontierEnd - ctx->frontierPtr) {
            uint32_t start = ctx->frontierPtr;
            ctx->curLabStart = start;
            ctx->dstPtr = start;
            ctx->dstEnd = ctx->frontierEnd;
            ctx->curLabIsFrontier = 1u;
            return 1;
        }
    }

    /* Leave ctx in a safe empty state so subsequent checks fail cleanly. */
    ctx->curLabStart = ctx->frontierPtr;
    ctx->dstPtr = ctx->frontierPtr;
    ctx->dstEnd = ctx->frontierEnd;
    ctx->curLabIsFrontier = 1u;
    return 0;
}

void ch_gc_finish_minor_labs(ChGcCtx *ctx) {
    if (ctx->curLabIsFrontier != 0u) {
        ctx->frontierPtr = ctx->dstPtr;
    } else {
        uint32_t rem = ctx->dstEnd - ctx->dstPtr;
        if (rem > 0u) {
            ch_gc_free_stamp_and_push(
                ctx->base, ctx->dstPtr, rem,
                ctx->freeListHeads, &ctx->freeListMask, &ctx->freeListBytes
            );
        }
        ctx->curLabIsFrontier = 1u;
        ctx->dstPtr = ctx->frontierPtr;
        ctx->dstEnd = ctx->frontierEnd;
    }
}

/* -------------------------------------------------------------------------
 * Cell Copy & Evacuation Core
 * ------------------------------------------------------------------------- */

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

/* Minor GC uses LIFO DFS evacuation so each object and its owned children promote
 * contiguously (preserving mutator cache locality and coalesced free-list spans). */
static inline __attribute__((always_inline)) void ch_gc_push_copied(ChGcCtx * __restrict ctx, uint32_t k, const uint8_t *dstRaw, uint32_t dstOff) {
    if (k <= 20u && ((CH_GC_SCANNABLE_KIND_MASK >> k) & 1u) != 0u) {
        if (k != CH_CELL_DOUBLE_ARRAY) {
            ch_gc_push_evac(ctx, dstOff);
        } else {
            uint32_t pad = 0u;
            memcpy(&pad, dstRaw + offsetof(ChDoubleArrayCell, pad), 4u);
            if (pad != 0u) ch_gc_push_evac(ctx, dstOff);
        }
    }
}

static inline __attribute__((always_inline)) uint32_t ch_gc_forward(uint8_t *srcRaw, ChCellHeader hdr, uint32_t dstOff) {
    hdr.flags |= CH_FLAG_FORWARDED;
    hdr.extra = dstOff;
    memcpy(srcRaw, &hdr, sizeof(hdr));
    return dstOff;
}

/* Copies one cell and returns its new offset. Not inline: each scan function has 28 places that copy a cell, and the
 * inline copies were 340 KB of code. Only the hottest loop has a short inline version (ch_gc_evacuate_small). */
// @ref LLP 0002#copy-of-a-cell -- one function for all scans, and the inline version for small cells
static CH_NOINLINE uint32_t ch_gc_evacuate_core(ChGcCtx * __restrict ctx, uint32_t off) {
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
        if (__builtin_expect(inlineSize64 > (uint64_t)(ctx->dstEnd - ctx->dstPtr), 0)) {
            if (ctx->isMajor == 0u && ctx->useFreeLists != 0u && inlineSize64 <= (uint64_t)UINT32_MAX) {
                (void)ch_gc_refill_lab(ctx, (uint32_t)inlineSize64, 1);
            } else if (ctx->growDst != NULL) {
                ctx->growDst(ctx->growDstCtx, ctx, inlineSize64);
            }
            if (inlineSize64 > (uint64_t)(ctx->dstEnd - ctx->dstPtr)) {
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
            ctx->promotedBytes += (uint64_t)inlineSize;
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
            if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
                ch_gc_mark_black_allocated(ctx, dstOff, inlineSize);
            }
            return ch_gc_forward(srcRaw, hdr, dstOff);
        }
    }

    uint32_t size = ch_gc_cell_size_fast(srcRaw, hdr);
    if (__builtin_expect(size > ctx->dstEnd - ctx->dstPtr, 0)) {
        if (ctx->isMajor == 0u && ctx->useFreeLists != 0u) {
            if (!ch_gc_refill_lab(ctx, size, 0)) {
                ctx->poisoned = 1u;
                return off;
            }
        } else {
            ctx->poisoned = 1u;
            return off;
        }
    }
    uint32_t dstOff = ctx->dstPtr;
    ctx->dstPtr += size;
    ctx->promotedBytes += (uint64_t)size;
    uint8_t *dstRaw = base + dstOff;
    ch_gc_copy_cell(dstRaw, srcRaw, size);

    dstRaw[offsetof(ChCellHeader, flags)] = (uint8_t)((hdr.flags & ~(CH_FLAG_REMEMBERED | CH_FLAG_FORWARDED)) | CH_FLAG_OLD_GEN);

    if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_ARRAY_BUFFER &&
                         (hdr.aux & CH_AB_AUX_INLINE) != 0 &&
                         (hdr.flags & CH_FLAG_DETACHED) == 0, 0)) {
        uint8_t *inlineData = dstRaw + sizeof(ChArrayBufferCell);
        memcpy(dstRaw + offsetof(ChArrayBufferCell, data), &inlineData, sizeof(inlineData));
    }

    if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        ch_gc_mark_black_allocated(ctx, dstOff, size);
    }

    if (__builtin_expect(ctx->isMajor == 0u, 1)) ch_gc_push_copied(ctx, (uint32_t)hdr.kind, dstRaw, dstOff);
    return ch_gc_forward(srcRaw, hdr, dstOff);
}

/* The same copy for the cells that a minor GC without incremental marking finds most often: at most 64 bytes, and room
 * in the current destination. All other cells go to ch_gc_evacuate_core. */
static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_small(ChGcCtx * __restrict ctx, uint32_t off) {
    uint8_t * __restrict base = ctx->base;
    uint8_t *srcRaw = base + off;
    ChCellHeader hdr;
    memcpy(&hdr, srcRaw, sizeof(hdr));
    if ((hdr.flags & CH_FLAG_FORWARDED) != 0) return hdr.extra;
    const uint32_t k = (uint32_t)hdr.kind;
    /* These kinds need more than a copy of their bytes. */
    if (__builtin_expect((k == CH_CELL_STRING_EXT && (hdr.flags & CH_FLAG_HOST_ARENA) != 0) || k == CH_CELL_ARRAY_BUFFER, 0)) {
        return ch_gc_evacuate_core(ctx, off);
    }
    const uint32_t size = ch_gc_cell_size_fast(srcRaw, hdr);
    const uint32_t dstOff = ctx->dstPtr;
    if (__builtin_expect(size > 64u || size > ctx->dstEnd - dstOff, 0)) return ch_gc_evacuate_core(ctx, off);
    ctx->dstPtr = dstOff + size;
    ctx->promotedBytes += (uint64_t)size;
    uint8_t *dstRaw = base + dstOff;
    /* Cells have at least 16 bytes, and their sizes are multiples of 8. */
    uint32_t c = 0u;
    do {
        memcpy(dstRaw + c, srcRaw + c, 16u);
        c += 16u;
    } while (c + 16u <= size);
    if (c < size) memcpy(dstRaw + c, srcRaw + c, 8u);
    dstRaw[offsetof(ChCellHeader, flags)] = (uint8_t)((hdr.flags & ~(CH_FLAG_REMEMBERED | CH_FLAG_FORWARDED)) | CH_FLAG_OLD_GEN);
    ch_gc_push_copied(ctx, k, dstRaw, dstOff);
    return ch_gc_forward(srcRaw, hdr, dstOff);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_minor(ChGcCtx * __restrict ctx, uint32_t off) {
    uint32_t nStart = ctx->nurseryStart;
    uint32_t nLen = ctx->nurseryEnd - nStart;
    if ((uint32_t)(off - nStart) >= nLen) {
        return off;
    }
    return ch_gc_evacuate_core(ctx, off);
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_minor_inc(ChGcCtx * __restrict ctx, uint32_t off) {
    uint32_t nStart = ctx->nurseryStart;
    uint32_t nLen = ctx->nurseryEnd - nStart;
    if ((uint32_t)(off - nStart) < nLen) {
        return ch_gc_evacuate_core(ctx, off);
    }
    if (off != 0u) ch_gc_mark_gray(ctx, off);
    return off;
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

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_sv_minor_small(ChGcCtx * __restrict ctx, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (((0x37u >> tag) & 1u) == 0) return sv;
    uint32_t off = sv & ~CH_STAG_MASK;
    uint32_t nStart = ctx->nurseryStart;
    if ((uint32_t)(off - nStart) >= (ctx->nurseryEnd - nStart)) return sv;
    return ch_gc_evacuate_small(ctx, off) | tag;
}

static inline __attribute__((always_inline)) uint32_t ch_gc_evacuate_sv_minor_inc(ChGcCtx * __restrict ctx, uint32_t sv) {
    uint32_t tag = sv & CH_STAG_MASK;
    if (((0x37u >> tag) & 1u) == 0) return sv;
    uint32_t off = sv & ~CH_STAG_MASK;
    uint32_t nStart = ctx->nurseryStart;
    if ((uint32_t)(off - nStart) < (ctx->nurseryEnd - nStart)) {
        return ch_gc_evacuate_core(ctx, off) | tag;
    }
    if (off != 0u) {
        if (tag == CH_STAG_BOXED_DOUBLE || tag == CH_STAG_STRING) {
            ch_gc_mark_black_allocated(ctx, off, 16u);
        } else {
            ch_gc_mark_gray(ctx, off);
        }
    }
    return sv;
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
                    ctx->dictShapeStore != NULL && CH_SHAPE_IS_DICT(hdr.extra)) {              \
                    ch_shape_dict_mark_live(ctx->dictShapeStore, hdr.extra);                   \
                }                                                                              \
                memcpy(&ov, raw + offsetof(ChObjectCell, overflow), 4u);                       \
                memcpy(&pr, raw + offsetof(ChObjectCell, proto), 4u);                          \
                if (pr != 0) {                                                                 \
                    uint32_t npr = EVAC_PTR(ctx, pr);                                          \
                    if (npr != pr) memcpy(raw + offsetof(ChObjectCell, proto), &npr, 4u);      \
                }                                                                              \
                uint32_t cap = (uint32_t)hdr.aux;                                              \
                uint8_t *slotBase = raw + sizeof(ChObjectCell);                                \
                uint32_t i = cap;                                                              \
                if ((i & 1u) != 0u) {                                                          \
                    i--;                                                                       \
                    uint32_t sv = 0;                                                           \
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);                                \
                    uint32_t nsv = EVAC_SV(ctx, sv);                                           \
                    if (nsv != sv) memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);                \
                }                                                                              \
                while (i >= 2u) {                                                              \
                    i -= 2u;                                                                   \
                    uint64_t pair = 0;                                                         \
                    memcpy(&pair, slotBase + (size_t)i * 4u, 8u);                              \
                    /* Both slots SMI (tag 3) or IMM (tag 7): skip both without branching. */  \
                    if ((pair & UINT64_C(0x0000000300000003)) == UINT64_C(0x0000000300000003)) { \
                        continue;                                                              \
                    }                                                                          \
                    uint32_t sv0 = (uint32_t)pair;                                             \
                    uint32_t sv1 = (uint32_t)(pair >> 32);                                     \
                    if ((((0x37u >> (sv0 & 7u)) & 1u) != 0u) && (sv0 & ~7u) != 0u) {           \
                        __builtin_prefetch(base + (sv0 & ~7u), 0, 1);                          \
                    }                                                                          \
                    uint32_t nsv1 = EVAC_SV(ctx, sv1);                                         \
                    uint32_t nsv0 = EVAC_SV(ctx, sv0);                                         \
                    if ((nsv0 ^ sv0) | (nsv1 ^ sv1)) {                                         \
                        uint64_t npair = (uint64_t)nsv0 | ((uint64_t)nsv1 << 32);              \
                        memcpy(slotBase + (size_t)i * 4u, &npair, 8u);                         \
                    }                                                                          \
                }                                                                              \
                if (ov != 0) {                                                                 \
                    uint32_t nov = EVAC_PTR(ctx, ov);                                          \
                    if (nov != ov) memcpy(raw + offsetof(ChObjectCell, overflow), &nov, 4u);   \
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
                uint32_t i = 0;                                                                \
                for (; i + 2u <= count; i += 2u) {                                             \
                    uint64_t pair = 0;                                                         \
                    memcpy(&pair, slotBase + (size_t)i * 4u, 8u);                              \
                    if ((pair & UINT64_C(0x0000000300000003)) == UINT64_C(0x0000000300000003)) { \
                        continue;                                                              \
                    }                                                                          \
                    uint32_t sv0 = (uint32_t)pair;                                             \
                    uint32_t sv1 = (uint32_t)(pair >> 32);                                     \
                    uint32_t nsv0 = EVAC_SV(ctx, sv0);                                         \
                    uint32_t nsv1 = EVAC_SV(ctx, sv1);                                         \
                    if ((nsv0 ^ sv0) | (nsv1 ^ sv1)) {                                         \
                        uint64_t npair = (uint64_t)nsv0 | ((uint64_t)nsv1 << 32);              \
                        memcpy(slotBase + (size_t)i * 4u, &npair, 8u);                         \
                    }                                                                          \
                }                                                                              \
                if (i < count) {                                                               \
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
                    if (ctx->isMarkOnly != 0u && hdr.aux == CH_ELEM_PACKED_DOUBLE &&           \
                        (hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0u) {                         \
                        ch_gc_mark_black_allocated(ctx, st, 16u);                              \
                    } else {                                                                   \
                        uint32_t nst = EVAC_PTR(ctx, st);                                      \
                        if (nst != st) memcpy(raw + offsetof(ChArrayCell, storage), &nst, 4u); \
                    }                                                                          \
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
    if (__builtin_expect(ctx->isMarkOnly != 0u, 0)) {
        if (off != 0u) ch_gc_mark_gray(ctx, off);
        return off;
    }
    if (ctx->isMajor) {
        return ch_gc_evacuate_major(ctx, off);
    }
    if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        return ch_gc_evacuate_minor_inc(ctx, off);
    }
    return ch_gc_evacuate_minor(ctx, off);
}

uint64_t ch_gc_evacuate_val(ChGcCtx *ctx, uint64_t val) {
    if (val < CH_FIRST_PTR_BITS) return val;
    uint32_t off = (uint32_t)val;
    if (off == 0) return val;
    if (__builtin_expect(ctx->isMarkOnly != 0u, 0)) {
        if ((val & CH_PTAG_MASK) == CH_PTAG_STRING) {
            ch_gc_mark_black_allocated(ctx, off, 16u);
        } else {
            ch_gc_mark_gray(ctx, off);
        }
        return val;
    }
    uint32_t noff;
    if (ctx->isMajor) {
        noff = ch_gc_evacuate_major(ctx, off);
    } else if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        uint32_t nStart = ctx->nurseryStart;
        if ((uint32_t)(off - nStart) < (ctx->nurseryEnd - nStart)) {
            noff = ch_gc_evacuate_core(ctx, off);
        } else {
            if ((val & CH_PTAG_MASK) == CH_PTAG_STRING) {
                ch_gc_mark_black_allocated(ctx, off, 16u);
            } else {
                ch_gc_mark_gray(ctx, off);
            }
            noff = off;
        }
    } else {
        noff = ch_gc_evacuate_minor(ctx, off);
    }
    return (val & 0xffffffff00000000ULL) | (uint64_t)noff;
}

void ch_gc_evacuate_val_slice(ChGcCtx *ctx, uint64_t *vals, uint32_t count) {
    if (__builtin_expect(ctx->isMarkOnly != 0u, 0)) {
        for (uint32_t i = 0; i < count; i++) {
            uint64_t v = vals[i];
            if (v >= CH_FIRST_PTR_BITS) {
                uint32_t off = (uint32_t)v;
                if (off != 0u) {
                    if ((v & CH_PTAG_MASK) == CH_PTAG_STRING) {
                        ch_gc_mark_black_allocated(ctx, off, 16u);
                    } else {
                        ch_gc_mark_gray(ctx, off);
                    }
                }
            }
        }
        return;
    }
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
    } else if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        uint32_t nStart = ctx->nurseryStart;
        uint32_t nLen = ctx->nurseryEnd - nStart;
        for (uint32_t i = 0; i < count; i++) {
            uint64_t v = vals[i];
            if (v >= CH_FIRST_PTR_BITS) {
                uint32_t off = (uint32_t)v;
                if ((uint32_t)(off - nStart) < nLen) {
                    uint32_t noff = ch_gc_evacuate_core(ctx, off);
                    vals[i] = (v & 0xffffffff00000000ULL) | (uint64_t)noff;
                } else if (off != 0u) {
                    if ((v & CH_PTAG_MASK) == CH_PTAG_STRING) {
                        ch_gc_mark_black_allocated(ctx, off, 16u);
                    } else {
                        ch_gc_mark_gray(ctx, off);
                    }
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
    if (__builtin_expect(ctx->isMarkOnly != 0u, 0)) {
        while (cur <= topFp) {
            if (cur->closure != 0u) ch_gc_mark_gray(ctx, cur->closure);
            (void)ch_gc_evacuate_val(ctx, cur->thisVal);
            (void)ch_gc_evacuate_val(ctx, cur->newTarget);
            uint32_t numRegs = funcMeta[cur->fnId].numRegs;
            uint64_t *rBase = cur->regs;
            if (rBase != NULL) {
                uint64_t *argBase = (uint64_t *)cur->argPtr;
                if (argBase != NULL && argBase < rBase && (prevRegsEnd == NULL || argBase >= prevRegsEnd)) {
                    ch_gc_evacuate_val_slice(ctx, argBase, cur->argc);
                }
                if ((cur->pad & CH_FRAME_LIVE_MASK_FLAG) != 0u) {
                    uint32_t lm = cur->pad & 0x7fffffffu;
                    while (lm != 0u) {
                        uint32_t idx = (uint32_t)__builtin_ctz(lm);
                        lm &= lm - 1u;
                        (void)ch_gc_evacuate_val(ctx, rBase[idx]);
                    }
                } else {
                    ch_gc_evacuate_val_slice(ctx, rBase, numRegs);
                }
                prevRegsEnd = rBase + numRegs;
            }
            cur++;
        }
        return;
    }
    while (cur <= topFp) {
        if (cur->closure != 0) {
            cur->closure = ch_gc_evacuate_ptr(ctx, cur->closure);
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
            if ((cur->pad & CH_FRAME_LIVE_MASK_FLAG) != 0u) {
                uint32_t lm = cur->pad & 0x7fffffffu;
                while (lm != 0u) {
                    uint32_t idx = (uint32_t)__builtin_ctz(lm);
                    lm &= lm - 1u;
                    rBase[idx] = ch_gc_evacuate_val(ctx, rBase[idx]);
                }
            } else {
                ch_gc_evacuate_val_slice(ctx, rBase, numRegs);
            }
            prevRegsEnd = rBase + numRegs;
        }
        cur++;
    }
}

void ch_gc_dfs_scan_evac(ChGcCtx *ctx) {
    uint8_t *base = ctx->base;
    if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        while (ctx->evacStackCount > 0u) {
            uint32_t cnt = ctx->evacStackCount - 1u;
            ctx->evacStackCount = cnt;
            uint32_t off = ctx->evacStack[cnt];
            uint8_t *raw = base + off;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor_inc, ch_gc_evacuate_sv_minor_inc);
        }
    } else {
        while (ctx->evacStackCount > 0u) {
            uint32_t cnt = ctx->evacStackCount - 1u;
            ctx->evacStackCount = cnt;
            uint32_t off = ctx->evacStack[cnt];
            uint8_t *raw = base + off;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor, ch_gc_evacuate_sv_minor_small);
        }
    }
}

void ch_gc_minor_scan_remembered(ChGcCtx *ctx, const uint32_t *remembered, uint32_t count) {
    uint8_t *base = ctx->base;
    if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        for (uint32_t r = 0; r < count; r++) {
            uint32_t oldOff = remembered[r];
            uint8_t *raw = base + oldOff;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            hdr.flags &= (uint8_t)~CH_FLAG_REMEMBERED;
            memcpy(raw, &hdr, sizeof(hdr));
            if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_FREE, 0)) continue;
            if ((uint32_t)hdr.kind == CH_CELL_SV_ARRAY) {
                uint32_t pad = 0;
                memcpy(&pad, raw + offsetof(ChSmallValueArrayCell, pad), 4u);
                if (__builtin_expect(pad != 0, 0)) {
                    uint32_t npad = ch_gc_evacuate_minor_inc(ctx, pad);
                    if (npad != pad) {
                        memcpy(raw + offsetof(ChSmallValueArrayCell, pad), &npad, 4u);
                        if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
                    }
                }
                uint32_t len = 0;
                memcpy(&len, raw + offsetof(ChSmallValueArrayCell, len), 4u);
                uint8_t *slotBase = raw + sizeof(ChSmallValueArrayCell);
                for (uint32_t i = 0; i < len; i++) {
                    uint32_t sv = 0;
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);
                    uint32_t nsv = ch_gc_evacuate_sv_minor_inc(ctx, sv);
                    if (nsv != sv) {
                        memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);
                        if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
                    }
                }
            } else {
                CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor_inc, ch_gc_evacuate_sv_minor_inc);
                if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
            }
        }
    } else {
        for (uint32_t r = 0; r < count; r++) {
            uint32_t oldOff = remembered[r];
            uint8_t *raw = base + oldOff;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            hdr.flags &= (uint8_t)~CH_FLAG_REMEMBERED;
            memcpy(raw, &hdr, sizeof(hdr));
            if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_FREE, 0)) continue;
            if ((uint32_t)hdr.kind == CH_CELL_SV_ARRAY) {
                uint32_t pad = 0;
                memcpy(&pad, raw + offsetof(ChSmallValueArrayCell, pad), 4u);
                if (__builtin_expect(pad != 0, 0)) {
                    uint32_t npad = ch_gc_evacuate_minor(ctx, pad);
                    if (npad != pad) {
                        memcpy(raw + offsetof(ChSmallValueArrayCell, pad), &npad, 4u);
                        if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
                    }
                }
                uint32_t len = 0;
                memcpy(&len, raw + offsetof(ChSmallValueArrayCell, len), 4u);
                uint8_t *slotBase = raw + sizeof(ChSmallValueArrayCell);
                for (uint32_t i = 0; i < len; i++) {
                    uint32_t sv = 0;
                    memcpy(&sv, slotBase + (size_t)i * 4u, 4u);
                    uint32_t nsv = ch_gc_evacuate_sv_minor(ctx, sv);
                    if (nsv != sv) {
                        memcpy(slotBase + (size_t)i * 4u, &nsv, 4u);
                        if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
                    }
                }
            } else {
                CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor, ch_gc_evacuate_sv_minor);
                if (ctx->evacStackCount > 0u) ch_gc_dfs_scan_evac(ctx);
            }
        }
    }
}

void ch_gc_scan_cells_for_mark(ChGcCtx *ctx, const uint32_t *offsets, uint32_t count, uint32_t clearRemembered) {
    uint8_t *base = ctx->base;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t off = offsets[i];
        uint8_t *raw = base + off;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        if (clearRemembered && (hdr.flags & CH_FLAG_REMEMBERED) != 0u) {
            hdr.flags &= (uint8_t)~CH_FLAG_REMEMBERED;
            memcpy(raw, &hdr, sizeof(hdr));
        }
        if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_FREE, 0)) continue;
        CH_GC_SCAN_CELL_BODY(ch_gc_mark_ptr_noop, ch_gc_mark_sv_noop);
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
    } else if (__builtin_expect(ctx->isIncMarking != 0u, 0)) {
        while (scanPtr < ctx->dstPtr) {
            __builtin_prefetch(base + scanPtr + 256u, 0, 1);
            uint8_t *raw = base + scanPtr;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            uint32_t size = ch_gc_cell_size(raw, hdr);
            CH_GC_SCAN_CELL_BODY(ch_gc_evacuate_minor_inc, ch_gc_evacuate_sv_minor_inc);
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

uint32_t ch_gc_mark_slice(ChGcCtx *ctx, uint32_t byteBudget) {
    uint64_t startMarked = ctx->markedBytes;
    uint64_t budget64 = (uint64_t)byteBudget;
    uint8_t *base = ctx->base;
    while (ctx->markStackCount > 0u && (ctx->markedBytes - startMarked) < budget64) {
        uint32_t cnt = ctx->markStackCount - 1u;
        ctx->markStackCount = cnt;
        uint32_t off = ctx->markStack[cnt];
        if (cnt >= 4u) {
            __builtin_prefetch(base + ctx->markStack[cnt - 4u], 0, 1);
        }
        if (cnt >= 8u) {
            __builtin_prefetch(base + ctx->markStack[cnt - 8u], 0, 1);
        }
        uint8_t *raw = base + off;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        uint32_t size = ch_gc_cell_size_fast(raw, hdr);
        ctx->markedBytes += (uint64_t)size;
        if (__builtin_expect((uint32_t)hdr.kind == CH_CELL_FREE, 0)) continue;
        CH_GC_SCAN_CELL_BODY(ch_gc_mark_ptr_noop, ch_gc_mark_sv_noop);
    }
    uint64_t delta = ctx->markedBytes - startMarked;
    return delta > (uint64_t)UINT32_MAX ? UINT32_MAX : (uint32_t)delta;
}

static uint32_t ch_gc_sweep_slice_core(
    uint8_t *base,
    uint32_t cursor,
    uint32_t sweepEnd,
    uint32_t byteBudget,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *oldPtrInOut,
    uint64_t *sweptLiveBytesInOut,
    uint32_t *scannedOut
) {
    uint32_t scanned = 0u;
    uint32_t endGran = (sweepEnd - markBase) >> 3;
    uint32_t endWord = (endGran + 63u) >> 6;
    uint64_t liveAcc = 0ULL;
    while (cursor < sweepEnd && scanned < byteBudget) {
        uint32_t gran = (cursor - markBase) >> 3;
        uint32_t wordIdx = gran >> 6;
        uint32_t bitIdx = gran & 63u;
        uint64_t shifted = markBitmap[wordIdx] >> bitIdx;
        if ((shifted & 1ULL) != 0ULL) {
            __builtin_prefetch(base + cursor + 256u, 0, 1);
            const uint8_t *raw = base + cursor;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            uint32_t sz = ch_gc_cell_size_fast(raw, hdr);
            cursor += sz;
            scanned += sz;
            liveAcc += (uint64_t)sz;
        } else {
            /* Every 0-bit from a cell boundary to the next 1-bit in markBitmap is dead
             * (live cells always have their start granule set and jump past interior 0-bits
             * above). Skip dead runs 64 granules (512 B) per word without touching dead DRAM. */
            uint32_t spanStart = cursor;
            if (shifted != 0ULL) {
                gran += (uint32_t)__builtin_ctzll(shifted);
            } else {
                wordIdx++;
                while (wordIdx < endWord && markBitmap[wordIdx] == 0ULL) {
                    wordIdx++;
                }
                if (wordIdx < endWord) {
                    gran = (wordIdx << 6) + (uint32_t)__builtin_ctzll(markBitmap[wordIdx]);
                } else {
                    gran = endGran;
                }
            }
            if (gran > endGran) gran = endGran;
            cursor = markBase + (gran << 3);
            uint32_t spanBytes = cursor - spanStart;
            /* Bitmap scan cost is ~1/16 of DRAM header scanning, so charge lightly. */
            scanned += (spanBytes >> 4) + 16u;
            if (cursor == sweepEnd && *oldPtrInOut == sweepEnd) {
                *oldPtrInOut = spanStart;
            } else {
                ch_gc_free_stamp_and_push(
                    base, spanStart, spanBytes,
                    freeListHeads, freeListMask, freeListBytes
                );
            }
        }
    }
    if (sweptLiveBytesInOut != NULL) {
        *sweptLiveBytesInOut += liveAcc;
    }
    if (scannedOut != NULL) {
        *scannedOut = scanned;
    }
    return cursor;
}

uint32_t ch_gc_sweep_slice(
    uint8_t *base,
    uint32_t cursor,
    uint32_t sweepEnd,
    uint32_t byteBudget,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t *freeListHeads,
    uint32_t *freeListMask,
    uint64_t *freeListBytes,
    uint32_t *oldPtrInOut,
    uint64_t *sweptLiveBytesInOut
) {
    return ch_gc_sweep_slice_core(
        base, cursor, sweepEnd, byteBudget,
        markBitmap, markBase,
        freeListHeads, freeListMask, freeListBytes,
        oldPtrInOut, sweptLiveBytesInOut, NULL
    );
}

/* -------------------------------------------------------------------------
 * Fast C Root & Finalizer Sweep Helpers
 * ------------------------------------------------------------------------- */

void ch_gc_evacuate_microtasks(ChGcCtx *ctx, ChMicrotaskEntry *buf, uint32_t head, uint32_t tail) {
    if (buf == NULL || head >= tail) return;
    if (__builtin_expect(ctx->isMarkOnly != 0u, 0)) {
        for (uint32_t i = head; i < tail; i++) {
            (void)ch_gc_evacuate_val(ctx, buf[i].callback);
            if (buf[i].arg0 != CH_ETAG_EMPTY) {
                (void)ch_gc_evacuate_val(ctx, buf[i].arg0);
            }
        }
        return;
    }
    for (uint32_t i = head; i < tail; i++) {
        buf[i].callback = ch_gc_evacuate_val(ctx, buf[i].callback);
        if (buf[i].arg0 != CH_ETAG_EMPTY) {
            buf[i].arg0 = ch_gc_evacuate_val(ctx, buf[i].arg0);
        }
    }
}

void ch_gc_clear_ephemeral_caches(ChVmState *vm) {
    ChForInCacheEntry *fi = vm->forInCache;
    for (uint32_t i = 0u; i < CH_FOR_IN_CACHE_SIZE; i++) {
        if (fi[i].keys != 0u) {
            memset(&fi[i], 0, sizeof(ChForInCacheEntry));
        }
    }
    ChObjectKeysCacheEntry *ok = vm->objectKeysCache;
    for (uint32_t i = 0u; i < CH_OBJECT_KEYS_CACHE_SIZE; i++) {
        if (ok[i].keys != 0u) {
            ok[i].shape = 0u;
            ok[i].keys = 0u;
        }
    }
    ChSymForEntry *sf = vm->symForCache;
    for (uint32_t i = 0u; i < CH_SYMFOR_CACHE_SIZE; i++) {
        if (sf[i].sym != 0u) {
            memset(&sf[i], 0, sizeof(ChSymForEntry));
        }
    }
    vm->utf16CacheKey[0] = 0u;
    vm->utf16CacheKey[1] = 0u;
    vm->utf16CacheLen[0] = 0u;
    vm->utf16CacheLen[1] = 0u;
}

#define CH_GC_IMPLICIT_NATIVE_OBJECT_BYTES 4096ULL
#define CH_GC_IMPLICIT_HOST_FUNCTION_BYTES 256ULL
#define CH_GC_MAX_EXPLICIT_PRESSURE        ((uint64_t)(INT64_MAX / 4))

static inline __attribute__((always_inline)) void ch_gc_cell_native_bytes(
    const uint8_t *raw,
    ChCellHeader hdr,
    uint64_t *outTotal,
    uint64_t *outExplicit
) {
    switch ((uint32_t)hdr.kind) {
        case CH_CELL_NATIVE_STATE:
            if ((hdr.aux & CH_NS_AUX_HAS_PRESSURE) != 0u) {
                ChNativeStateCell ns;
                memcpy(&ns, raw, sizeof(ns));
                uint64_t raw64 = (uint64_t)ns.pad0 | ((uint64_t)ns.pad1 << 32);
                uint64_t bytes = raw64 < CH_GC_MAX_EXPLICIT_PRESSURE ? raw64 : CH_GC_MAX_EXPLICIT_PRESSURE;
                *outTotal = bytes;
                *outExplicit = bytes;
                return;
            }
            *outTotal = hdr.extra != 0u ? CH_GC_IMPLICIT_NATIVE_OBJECT_BYTES : 0ULL;
            *outExplicit = 0ULL;
            return;
        case CH_CELL_JSI_HOST_OBJ:
            if ((hdr.aux & CH_NS_AUX_HAS_PRESSURE) != 0u) {
                ChJsiHostObjectCell ho;
                memcpy(&ho, raw, sizeof(ho));
                *outTotal = (uint64_t)ho.pad;
                *outExplicit = (uint64_t)ho.pad;
                return;
            }
            *outTotal = CH_GC_IMPLICIT_NATIVE_OBJECT_BYTES;
            *outExplicit = 0ULL;
            return;
        case CH_CELL_HOST_OBJECT:
            *outTotal = CH_GC_IMPLICIT_NATIVE_OBJECT_BYTES;
            *outExplicit = 0ULL;
            return;
        case CH_CELL_NATIVE_FN:
            *outTotal = (hdr.flags & CH_FLAG_JSI_HOST_FN) != 0u ? CH_GC_IMPLICIT_HOST_FUNCTION_BYTES : 0ULL;
            *outExplicit = 0ULL;
            return;
        default:
            *outTotal = 0ULL;
            *outExplicit = 0ULL;
            return;
    }
}

ChGcFinalizerSweepResult ch_gc_sweep_nursery_finalizers(
    const uint8_t *base,
    const uint32_t *nurseryBuf,
    uint32_t nurseryCount,
    uint32_t *outSurvivingOld,
    uint32_t *outDead
) {
    ChGcFinalizerSweepResult res = {0};
    uint32_t surv = 0u, dead = 0u;
    for (uint32_t i = 0u; i < nurseryCount; i++) {
        const uint32_t off = nurseryBuf[i];
        const uint8_t *raw = base + off;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        if ((hdr.flags & CH_FLAG_FORWARDED) != 0u) {
            const uint32_t newOff = hdr.extra;
            outSurvivingOld[surv++] = newOff;
            const uint8_t *dstRaw = base + newOff;
            ChCellHeader dstHdr;
            memcpy(&dstHdr, dstRaw, sizeof(dstHdr));
            uint64_t wTot = 0ULL, wExp = 0ULL;
            ch_gc_cell_native_bytes(dstRaw, dstHdr, &wTot, &wExp);
            res.survivingTotalNative += wTot;
            res.survivingExplicit += wExp;
        } else {
            outDead[dead++] = off;
            uint64_t wTot = 0ULL, wExp = 0ULL;
            ch_gc_cell_native_bytes(raw, hdr, &wTot, &wExp);
            res.deadExplicit += wExp;
        }
    }
    res.survivingCount = surv;
    res.deadCount = dead;
    return res;
}

ChGcFinalizerSweepResult ch_gc_sweep_old_finalizers_mark(
    const uint8_t *base,
    uint32_t *oldBuf,
    uint32_t oldCount,
    uint32_t preMarkCutoff,
    const uint64_t *markBitmap,
    uint32_t markBase,
    uint32_t markCeiling,
    uint32_t oldPtr,
    uint32_t *outDead
) {
    ChGcFinalizerSweepResult res = {0};
    uint32_t surv = 0u, dead = 0u;
    for (uint32_t i = 0u; i < oldCount; i++) {
        const uint32_t off = oldBuf[i];
        int alive;
        if (off >= markCeiling) {
            alive = off < oldPtr;
        } else if (off >= markBase && markBitmap != NULL) {
            const uint32_t gran = (off - markBase) >> 3;
            alive = (int)((markBitmap[gran >> 6] >> (gran & 63u)) & 1ULL);
        } else {
            alive = 0;
        }
        if (alive) {
            oldBuf[surv++] = off;
            const uint8_t *raw = base + off;
            ChCellHeader hdr;
            memcpy(&hdr, raw, sizeof(hdr));
            uint64_t wTot = 0ULL, wExp = 0ULL;
            ch_gc_cell_native_bytes(raw, hdr, &wTot, &wExp);
            res.survivingTotalNative += wTot;
            res.survivingExplicit += wExp;
            if (i < preMarkCutoff) {
                res.survivingPreMarkNative += wTot;
            }
        } else {
            outDead[dead++] = off;
        }
    }
    res.survivingCount = surv;
    res.deadCount = dead;
    return res;
}

ChGcFinalizerSweepResult ch_gc_sweep_finalizers_major(
    const uint8_t *base,
    const uint32_t *nurseryBuf,
    uint32_t nurseryCount,
    uint32_t *oldBufInOut,
    uint32_t oldCount,
    uint32_t *outDead
) {
    ChGcFinalizerSweepResult res = {0};
    uint32_t surv = 0u, dead = 0u;
    /* Compact surviving old finalizers in-place first (surv <= i always holds), then append
     * surviving nursery finalizers into the reserved tail of oldBufInOut. */
    for (uint32_t i = 0u; i < oldCount; i++) {
        const uint32_t off = oldBufInOut[i];
        const uint8_t *raw = base + off;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        if ((hdr.flags & CH_FLAG_FORWARDED) != 0u) {
            const uint32_t newOff = hdr.extra;
            oldBufInOut[surv++] = newOff;
            const uint8_t *dstRaw = base + newOff;
            ChCellHeader dstHdr;
            memcpy(&dstHdr, dstRaw, sizeof(dstHdr));
            uint64_t wTot = 0ULL, wExp = 0ULL;
            ch_gc_cell_native_bytes(dstRaw, dstHdr, &wTot, &wExp);
            res.survivingTotalNative += wTot;
            res.survivingExplicit += wExp;
        } else {
            outDead[dead++] = off;
        }
    }
    for (uint32_t i = 0u; i < nurseryCount; i++) {
        const uint32_t off = nurseryBuf[i];
        const uint8_t *raw = base + off;
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        if ((hdr.flags & CH_FLAG_FORWARDED) != 0u) {
            const uint32_t newOff = hdr.extra;
            oldBufInOut[surv++] = newOff;
            const uint8_t *dstRaw = base + newOff;
            ChCellHeader dstHdr;
            memcpy(&dstHdr, dstRaw, sizeof(dstHdr));
            uint64_t wTot = 0ULL, wExp = 0ULL;
            ch_gc_cell_native_bytes(dstRaw, dstHdr, &wTot, &wExp);
            res.survivingTotalNative += wTot;
            res.survivingExplicit += wExp;
        } else {
            outDead[dead++] = off;
        }
    }
    res.survivingCount = surv;
    res.deadCount = dead;
    return res;
}

void ch_gc_sum_native_pressure(
    const uint8_t *base,
    const uint32_t *buf,
    uint32_t count,
    uint64_t *outTotal,
    uint64_t *outExplicit
) {
    uint64_t total = 0ULL, expl = 0ULL;
    for (uint32_t i = 0u; i < count; i++) {
        const uint8_t *raw = base + buf[i];
        ChCellHeader hdr;
        memcpy(&hdr, raw, sizeof(hdr));
        uint64_t wTot = 0ULL, wExp = 0ULL;
        ch_gc_cell_native_bytes(raw, hdr, &wTot, &wExp);
        total += wTot;
        expl += wExp;
    }
    *outTotal = total;
    *outExplicit = expl;
}

static int ch_gc_visit_one_collection(
    ChGcCtx *ctx,
    const ChGcResolveInfo *info,
    ChCollTable *t,
    uint32_t from,
    uint32_t gcId
) {
    const uint32_t n = t->count;
    if (from >= n || t->visitedGC == gcId || t->entries == NULL) return 0;
    if (ch_gc_resolve_alive(info, t->owner) == 0u) return 0;

    int visitedAny = 0;
    ChCollEntry *ents = t->entries;
    if (t->isSet == CH_COLL_KIND_MAP || t->isSet == CH_COLL_KIND_SET) {
        t->visitedGC = gcId;
        const int hasValues = t->isSet == CH_COLL_KIND_MAP;
        if (ctx->isMarkOnly != 0u) {
            for (uint32_t i = from; i < n; i++) {
                if (ents[i].alive == 0u) continue;
                if (ents[i].key >= CH_FIRST_PTR_BITS) (void)ch_gc_evacuate_val(ctx, ents[i].key);
                if (hasValues && ents[i].value >= CH_FIRST_PTR_BITS) (void)ch_gc_evacuate_val(ctx, ents[i].value);
                visitedAny = 1;
            }
        } else {
            for (uint32_t i = from; i < n; i++) {
                if (ents[i].alive == 0u) continue;
                if (ents[i].key >= CH_FIRST_PTR_BITS) ents[i].key = ch_gc_evacuate_val(ctx, ents[i].key);
                if (hasValues && ents[i].value >= CH_FIRST_PTR_BITS) ents[i].value = ch_gc_evacuate_val(ctx, ents[i].value);
                visitedAny = 1;
            }
        }
    } else if (t->isSet == CH_COLL_KIND_WEAKMAP) {
        if (ctx->isMarkOnly != 0u) {
            for (uint32_t i = from; i < n; i++) {
                if (ents[i].alive == 0u) continue;
                if (ch_gc_resolve_alive(info, (uint32_t)ents[i].key) != 0u) {
                    (void)ch_gc_evacuate_val(ctx, ents[i].value);
                    visitedAny = 1;
                }
            }
        } else {
            for (uint32_t i = from; i < n; i++) {
                if (ents[i].alive == 0u) continue;
                if (ch_gc_resolve_alive(info, (uint32_t)ents[i].key) != 0u) {
                    ents[i].value = ch_gc_evacuate_val(ctx, ents[i].value);
                    visitedAny = 1;
                }
            }
        }
    }
    return visitedAny;
}

int ch_gc_visit_collections(
    ChGcCtx *ctx,
    ChVmState *vm,
    const ChGcResolveInfo *info,
    uint32_t gcId,
    int youngOnly
) {
    int visitedAny = 0;
    if (youngOnly != 0) {
        ChCollTable *t = vm->collYoungHead;
        while (t != NULL) {
            ChCollTable *next = t->nextYoung;
            if (t->youngFrom != 0u &&
                ch_gc_visit_one_collection(ctx, info, t, t->youngFrom - 1u, gcId)) {
                visitedAny = 1;
            }
            t = next;
        }
    } else if (vm->collCache != NULL) {
        const uint32_t mask = vm->collCacheMask;
        for (uint32_t i = 1u; i <= mask; i++) {
            if (vm->collCache[i].id == 0u) continue;
            ChCollTable *t = vm->collCache[i].table;
            if (t != NULL && ch_gc_visit_one_collection(ctx, info, t, 0u, gcId)) {
                visitedAny = 1;
            }
        }
    }
    return visitedAny;
}

static inline void ch_gc_note_collection_survived(
    ChCollTable *t,
    uint32_t owner,
    int64_t *liveBytesInOut
) {
    t->owner = owner;
    t->inYoungList = 0u;
    t->youngFrom = 0u;
    t->nextYoung = NULL;
    if (t->isSet <= CH_COLL_KIND_SET) {
        *liveBytesInOut += ((int64_t)t->cap - (int64_t)t->countedCap) * (int64_t)CH_COLL_BYTES_PER_ENTRY;
        t->countedCap = t->cap;
    }
}

static void ch_gc_update_weak_keys(
    ChCollTable *t,
    uint32_t from,
    const ChGcResolveInfo *info
) {
    const uint32_t n = t->count;
    if (n == 0u || t->entries == NULL) return;
    ChCollEntry *ents = t->entries;
    const uint32_t start = (t->liveCount == n) ? (from < n ? from : n) : 0u;
    uint32_t w = start;
    int anyChanged = 0;
    for (uint32_t i = start; i < n; i++) {
        if (ents[i].alive == 0u) {
            anyChanged = 1;
            continue;
        }
        const uint64_t oldRaw = ents[i].key;
        const uint32_t oldOff = (uint32_t)oldRaw;
        const uint32_t newOff = ch_gc_resolve_alive(info, oldOff);
        if (newOff == 0u) {
            anyChanged = 1;
            continue;
        }
        if (newOff != oldOff) {
            ents[i].key = (oldRaw & CH_PTAG_MASK) | (uint64_t)newOff;
            anyChanged = 1;
        }
        if (w != i) ents[w] = ents[i];
        w++;
    }
    t->count = w;
    t->liveCount = w;
    t->firstLive = 0u;
    t->addressKeys = w;
    t->youngAddressKeys = 0u;
    if (w == 0u) {
        free(t->slots);
        t->slots = NULL;
        t->slotCount = 0u;
        t->used = 0u;
        t->minorGCs = 0u;
        t->majorGCs = 0u;
        t->validEpoch = 0u;
    } else if (anyChanged) {
        free(t->slots);
        t->slots = NULL;
        t->slotCount = 0u;
        t->used = 0u;
        t->minorGCs = UINT32_MAX;
        t->majorGCs = UINT32_MAX;
        t->validEpoch = 0u;
    }
}

void ch_gc_update_collections(
    ChVmState *vm,
    const ChGcResolveInfo *info,
    int isMinor,
    int64_t *liveBytesInOut
) {
    vm->collYoungBytes = 0u;
    if (isMinor != 0) {
        ChCollTable *t = vm->collYoungHead;
        vm->collYoungHead = NULL;
        while (t != NULL) {
            ChCollTable *next = t->nextYoung;
            const uint32_t newOwner = ch_gc_resolve_alive(info, t->owner);
            if (newOwner == 0u) {
                ch_coll_release(vm, t);
            } else {
                const uint32_t yf = t->youngFrom;
                ch_gc_note_collection_survived(t, newOwner, liveBytesInOut);
                if (yf != 0u && t->isSet >= CH_COLL_KIND_WEAKMAP) {
                    ch_gc_update_weak_keys(t, yf - 1u, info);
                }
            }
            t = next;
        }
    } else {
        vm->collYoungHead = NULL;
        *liveBytesInOut = 0;
        if (vm->collCache != NULL) {
            const uint32_t mask = vm->collCacheMask;
            for (uint32_t i = 1u; i <= mask; i++) {
                if (vm->collCache[i].id == 0u) continue;
                ChCollTable *t = vm->collCache[i].table;
                if (t == NULL) continue;
                const uint32_t newOwner = ch_gc_resolve_alive(info, t->owner);
                if (newOwner == 0u) {
                    ch_coll_release(vm, t);
                    continue;
                }
                t->countedCap = 0u;
                ch_gc_note_collection_survived(t, newOwner, liveBytesInOut);
                if (t->isSet >= CH_COLL_KIND_WEAKMAP) {
                    ch_gc_update_weak_keys(t, 0u, info);
                }
            }
        }
        ch_coll_rebuild_free_ids(vm);
        ch_coll_trim_pool(vm);
    }
}
