/*
 * Chamois Opt-In ARM64 Runtime JIT Shared Internals (Sources/CChamoisABI/JITInternal.h)
 *
 * Private header shared exclusively between JIT.c (Tier-1) and JITTier2.c (Tier-2).
 * Keeps DispatchABI.h minimal while sharing the executable code arena, ChJitState,
 * ChJitHelpers dispatch table, and ARM64 instruction encoders across both tiers.
 */

#ifndef CHAMOIS_JIT_INTERNAL_H
#define CHAMOIS_JIT_INTERNAL_H

#include "include/DispatchABI.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

#if defined(CH_ENABLE_JIT) && defined(__aarch64__) && !defined(_WIN32)
#  if defined(__APPLE__)
#    include <TargetConditionals.h>
#    if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE
#      define CH_JIT_ACTIVE 0
#    else
#      define CH_JIT_ACTIVE 1
#      include <sys/mman.h>
#      include <pthread.h>
#      include <libkern/OSCacheControl.h>
#    endif
#  elif defined(__linux__)
#    define CH_JIT_ACTIVE 1
#    include <sys/mman.h>
#  else
#    define CH_JIT_ACTIVE 0
#  endif
#else
#  define CH_JIT_ACTIVE 0
#endif

#if CH_JIT_ACTIVE

/* -------------------------------------------------------------------------
 * Executable Code Arena & VM-Scoped JIT State
 * ------------------------------------------------------------------------- */

#define CH_JIT_CHUNK_SIZE        (16u * 1024u * 1024u)
#define CH_JIT_DEFAULT_THRESHOLD 128u
#define CH_JIT_MAX_CODE_LEN      16384u
#define CH_JIT_HOT_DONE          0xFFFFu
#define CH_JIT_FAST_ENTRY_WORDS  32u
#define CH_JIT_FAST_ENTRY_BYTES  (CH_JIT_FAST_ENTRY_WORDS * 4u) /* 128 bytes */

#define CH_JIT_SLAB_SIZE         (1024u * 1024u)
#define CH_JIT_SLAB_HALF         (512u * 1024u)
#define CH_JIT_SLAB_MAX_HALF     (CH_JIT_SLAB_HALF - 64u)

/* Tier-2 per-function state values (ChJitState.t2State[fnId]) */
#define CH_T2_STATE_NONE         0u
#define CH_T2_STATE_ACTIVE       1u
#define CH_T2_STATE_DECLINED     2u

typedef struct ChJitChunk {
    struct ChJitChunk *next;
    uint8_t *base;
    size_t size;
    size_t used;
    size_t slabBase;
    size_t hotUsed;
    size_t coldUsed;
    int isSplit;
} ChJitChunk;

typedef struct ChJitDataBlock {
    struct ChJitDataBlock *next;
    void *ptr;
} ChJitDataBlock;

typedef struct {
    ChJitChunk *chunks;
    ChJitDataBlock *dataBlocks;
    uint16_t *hotness;
    uint32_t *compiledEpoch;
    uint8_t  *recompiled;
    uint16_t *missCount;
    uint8_t  *noArgs;
    /* Tier-2 metadata indexed by fnId (length hotnessCap) */
    uint8_t  *t2State;
    uint16_t *t2DeoptCount;
    uint8_t  *t2RecompCount;
    uint8_t **t1CodePtr;
    uint32_t *t1OrigWord0;
    uint32_t *t1OrigWord32;
    uint32_t hotnessCap;
    uint32_t compiledCount;
    uint32_t t2CompiledCount;
    uint32_t compileDepth;
} ChJitState;

typedef struct {
    uint32_t srcIdx;
    uint64_t targetAddr;
} JitAbsBl;

/* -------------------------------------------------------------------------
 * C Slow-Path Helpers Called from JIT Machine Code (Shared ChJitHelpers Table)
 * ------------------------------------------------------------------------- */

typedef struct {
    /* Offset 0: unified 12-entry SmallValue unpack LUT pinned in R_HELPERS (x27):
     *   [0..7]: ptrTagLut indexed by (sv & 7) for OBJECT(0), STRING(1), CLOSURE(4), CELL(5)
     *   [8..11]: immLut indexed by ((sv >> 3) - 1) + 8 for UNDEF(15), NULL(23), FALSE(31), TRUE(39) */
    uint64_t unpackLut[12];
    int32_t (*dispatchInterpreted)(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet);
    int32_t (*fuelTick)(ChVmState *vm);
    int32_t (*loadStr)(ChVmState *vm, ChCallFrame *fp, uint32_t strIdx, uint64_t *outVal);
    int32_t (*opAdd)(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*concat3)(ChVmState *vm, uint64_t a, uint64_t b, uint64_t c, uint64_t *outVal);
    int32_t (*opBinary)(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*opUnaryNum)(ChVmState *vm, uint32_t op, uint64_t val, uint64_t *outVal);
    int32_t (*opCompare)(ChVmState *vm, uint32_t op, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*toBool)(ChVmState *vm, uint64_t val);
    int32_t (*newObject)(ChVmState *vm, uint32_t inlineCap, uint64_t *outVal);
    int32_t (*newArray)(ChVmState *vm, uint32_t len, uint32_t elemKind, uint64_t *outVal);
    int32_t (*newObjBuf)(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal);
    int32_t (*newArrBuf)(ChVmState *vm, ChCallFrame *fp, uint32_t tplIdx, uint64_t *outVal);
    uint32_t (*switchInt)(uint64_t val, int32_t minVal, uint32_t range);
    int32_t (*switchStr)(ChVmState *vm, ChCallFrame *fp, uint64_t discVal, const uint32_t *payload, uint32_t log2Sz, uint32_t *outSlot);
    int32_t (*getProp)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*setProp)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint32_t rawAtom, uint64_t val, ChPic4 *ic);
    int32_t (*getElem)(ChVmState *vm, uint64_t obj, uint64_t key, uint64_t *outVal);
    int32_t (*setElem)(ChVmState *vm, ChCallFrame *fp, uint64_t obj, uint64_t key, uint64_t val);
    int32_t (*getLength)(ChVmState *vm, uint64_t obj, uint64_t *outVal);
    int32_t (*arrayPush)(ChVmState *vm, uint64_t arr, uint64_t val);
    int32_t (*newClosure)(ChVmState *vm, ChCallFrame *fp, uint32_t bx, uint64_t *outVal);
    int32_t (*setClUpval)(ChVmState *vm, uint64_t clVal, uint32_t idx, uint64_t val);
    int32_t (*newCell)(ChVmState *vm, uint64_t initVal, uint64_t *outVal);
    int32_t (*storeCell)(ChVmState *vm, uint64_t cellVal, uint64_t val, uint32_t checkTdz);
    int32_t (*tdzThrow)(ChVmState *vm);
    int32_t (*getGlobal)(ChVmState *vm, uint32_t atomId, ChPic4 *ic, uint64_t *outVal);
    int32_t (*setGlobal)(ChVmState *vm, uint32_t atomId, uint64_t val, ChPic4 *ic);
    int32_t (*call)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t callee, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*callMethod)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t thisVal, uint32_t atomId, ChPic4 *ic, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    int32_t (*construct)(ChVmState *vm, ChCallFrame *fp, uint32_t nregs, uint64_t ctor, const uint64_t *args, uint32_t argc, uint64_t *outRet);
    uint64_t (*typeOf)(ChVmState *vm, uint64_t val);
    int32_t (*loadThisSloppy)(ChVmState *vm, ChCallFrame *fp, uint64_t *outVal);
    int32_t (*instanceOf)(ChVmState *vm, uint64_t lhs, uint64_t rhs, uint64_t *outVal);
    int32_t (*setProto)(ChVmState *vm, uint64_t obj, uint64_t proto);
    int32_t (*superInit)(ChVmState *vm, uint64_t inst, uint64_t targetCtor, uint64_t *outVal);
    int32_t (*loadArguments)(ChVmState *vm, ChCallFrame *fp, uint32_t restStart, uint64_t *outVal);
    uint64_t (*unpackSv)(const uint8_t *cage, uint32_t sv);
    int32_t (*regexpTest)(ChVmState *vm, uint64_t thisVal, uint64_t arg0, uint64_t *outVal);
    int32_t (*regexpExec)(ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint32_t dstIsDead, uint64_t *outVal);
    int32_t (*strReplace)(ChVmState *vm, ChCallFrame *fp, uint64_t thisVal, uint64_t arg0, uint64_t arg1, uint32_t dstIsDead, uint64_t *outVal);
    int32_t (*regexpLiteral)(ChVmState *vm, uint64_t patVal, uint64_t flgVal, uint64_t *outVal);
    uint64_t (*mathPow)(double a, double b);
    void (*recompileFn)(ChVmState *vm, uint32_t fnId, uint32_t isEpochMiss);
    /* Tier-2 helpers */
    void (*t2Promote)(ChVmState *vm, uint32_t fnId);
    int32_t (*t2Deopt)(ChVmState *vm, ChCallFrame *fp, const uint64_t *gpRegs, const uint64_t *fpRegs,
                       const uint64_t *spillBase, const void *metaPtr, uint32_t deoptId, uint64_t *outRet);
    int32_t (*newObjectProto)(ChVmState *vm, uint32_t inlineCap, uint64_t protoVal, uint64_t *outVal);
    int32_t (*boxDouble)(ChVmState *vm, double num, uint32_t *outSv);
    int32_t (*writeBarrier)(ChVmState *vm, uint32_t objOff, uint32_t sv);
} ChJitHelpers;

extern const ChJitHelpers g_jit_helpers;

/* Shared JIT arena and metadata functions implemented in JIT.c */
int ch_jit_ensure_meta(ChJitState *st, uint32_t fnId);
void *ch_jit_alloc_data(ChJitState *st, size_t bytes);
#if defined(__APPLE__)
int ch_jit_reserve_split(
    ChJitState *st, size_t hotAligned, size_t coldMaxAligned,
    ChJitChunk **outChunk, uint8_t **outMainDst, uint8_t **outColdDst
);
#endif
uint8_t *ch_jit_commit_code(
    ChJitState *st, uint32_t *words, size_t wordCount,
    const JitAbsBl *absBls, uint32_t absBlCount
);
void ch_jit_patch_entry_jmp(uint8_t *oldCode, uint8_t *newCode);
void ch_jit_restore_entry_words(uint8_t *code, uint32_t w0, uint32_t w32);
int ch_jit_peek_global_sv(const ChVmState *vm, const ChPic4 *ic, uint32_t *outSv);
int ch_jit_peek_prop_sv(const ChVmState *vm, uint32_t objSv, const ChPic4 *pic, uint32_t *outSv);
int ch_jit_detect_apply_init_wrapper(
    const ChVmState *vm, const ChFuncMeta *wfm,
    uint32_t *outInitIc, uint32_t *outApplyIc, uint8_t *outReturnsInit,
    uint32_t *outFnProtoShape, uint16_t *outApplySlot
);

/* Tier-2 compiler & runtime entry points implemented in JITTier2.c */
int32_t chamois_jit_tier2_compile(ChVmState *vm, uint32_t fnId);
void chamois_jit_tier2_promote(ChVmState *vm, uint32_t fnId);
int32_t chamois_jit_tier2_deopt(
    ChVmState *vm, ChCallFrame *fp,
    const uint64_t *gpRegs, const uint64_t *fpRegs,
    const uint64_t *spillBase, const void *metaPtr,
    uint32_t deoptId, uint64_t *outRet
);

/* -------------------------------------------------------------------------
 * ARM64 Assembler & Instruction Buffer Shared by Tier-1 and Tier-2
 * ------------------------------------------------------------------------- */

enum {
    A64_EQ = 0, A64_NE = 1, A64_HS = 2, A64_LO = 3,
    A64_MI = 4, A64_PL = 5, A64_VS = 6, A64_VC = 7,
    A64_HI = 8, A64_LS = 9, A64_GE = 10, A64_LT = 11,
    A64_GT = 12, A64_LE = 13
};

/* Pinned registers:
 *   VM-global across ALL JIT functions (never clobbered by fastEntry):
 *     x19 = vm, x23 = cage, x26 = CH_FIRST_TAG_BITS, x27 = &g_jit_helpers, x28 = CH_ETAG_UNDEFINED
 *   Per-function in fastEntry:
 *     x20 = fp, x22 = fp->regs, x25 = consts (Tier-1) or allocatable callee-saved (Tier-2)
 *     x21, x24 = Tier-1 loop/BB cache or Tier-2 allocatable callee-saved
 */
enum {
    R_VM      = 19,
    R_FP      = 20,
    R_ARR1    = 21,
    R_REGS    = 22,
    R_CAGE    = 23,
    R_ARR0    = 24,
    R_CONSTS  = 25,
    R_TAGBASE = 26,
    R_HELPERS = 27,
    R_UNDEF   = 28,
    R_FP29    = 29,
    R_LR      = 30,
    R_SP      = 31,
    R_ZR      = 31,
};

typedef struct {
    uint32_t *words;
    uint32_t len;
    uint32_t cap;
    int oom;
    uint8_t zeroX21OnHelper; /* Tier-1 only: when 1, e_call_helper emits mov x21, xzr after blr */
} JitBuf;

static inline void jb_init(JitBuf *b, uint32_t cap) {
    b->words = (uint32_t *)malloc((size_t)cap * 4u);
    b->len = 0;
    b->cap = b->words ? cap : 0;
    b->oom = b->words ? 0 : 1;
    b->zeroX21OnHelper = 0u;
}

static inline void jb_free(JitBuf *b) {
    free(b->words);
    b->words = NULL;
    b->len = 0;
    b->cap = 0;
}

static inline uint32_t jb_emit(JitBuf *b, uint32_t insn) {
    if (__builtin_expect(b->oom, 0)) return 0;
    if (__builtin_expect(b->len >= b->cap, 0)) {
        uint32_t ncap = b->cap ? b->cap * 2u : 256u;
        uint32_t *nw = (uint32_t *)realloc(b->words, (size_t)ncap * 4u);
        if (!nw) { b->oom = 1; return 0; }
        b->words = nw;
        b->cap = ncap;
    }
    uint32_t idx = b->len++;
    b->words[idx] = insn;
    return idx;
}

static inline void e_nop(JitBuf *b) { jb_emit(b, 0xD503201Fu); }
static inline void e_movz64(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0xD2800000u | ((hw & 3u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movk64(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0xF2800000u | ((hw & 3u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movz32(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0x52800000u | ((hw & 1u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_movk32(JitBuf *b, uint32_t rd, uint16_t imm, uint32_t hw) {
    jb_emit(b, 0x72800000u | ((hw & 1u) << 21) | ((uint32_t)imm << 5) | (rd & 31u));
}
static inline void e_imm64(JitBuf *b, uint32_t rd, uint64_t v) {
    uint16_t p0 = (uint16_t)(v & 0xFFFFu);
    uint16_t p1 = (uint16_t)((v >> 16) & 0xFFFFu);
    uint16_t p2 = (uint16_t)((v >> 32) & 0xFFFFu);
    uint16_t p3 = (uint16_t)((v >> 48) & 0xFFFFu);
    int emitted = 0;
    if (p0) { e_movz64(b, rd, p0, 0); emitted = 1; }
    if (p1) { if (emitted) e_movk64(b, rd, p1, 1); else { e_movz64(b, rd, p1, 1); emitted = 1; } }
    if (p2) { if (emitted) e_movk64(b, rd, p2, 2); else { e_movz64(b, rd, p2, 2); emitted = 1; } }
    if (p3) { if (emitted) e_movk64(b, rd, p3, 3); else { e_movz64(b, rd, p3, 3); emitted = 1; } }
    if (!emitted) e_movz64(b, rd, 0, 0);
}
static inline void e_imm32(JitBuf *b, uint32_t rd, uint32_t v) {
    uint16_t lo = (uint16_t)(v & 0xFFFFu);
    uint16_t hi = (uint16_t)(v >> 16);
    if (lo || !hi) {
        e_movz32(b, rd, lo, 0);
        if (hi) e_movk32(b, rd, hi, 1);
    } else {
        e_movz32(b, rd, hi, 1);
    }
}

static inline void e_mov64(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0xAA0003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_mov32(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0x2A0003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_add64_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x91000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub64_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0xD1000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add32_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x11000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub32_imm(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x51000000u | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x0B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x4B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_adds32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x2B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_subs32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x6B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sub64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xCB000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_lsl1(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000400u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_add64_uxtw(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t sh) {
    jb_emit(b, 0x8B204000u | ((rm & 31u) << 16) | ((sh & 7u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_madd64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t ra) {
    jb_emit(b, 0x9B000000u | ((rm & 31u) << 16) | ((ra & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mul32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1B007C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_smull(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x9B207C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mul64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x9B007C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_smulh(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x9B407C00u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_cmp64(JitBuf *b, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xEB00001Fu | ((rm & 31u) << 16) | ((rn & 31u) << 5));
}
static inline void e_cmp32(JitBuf *b, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x6B00001Fu | ((rm & 31u) << 16) | ((rn & 31u) << 5));
}
static inline void e_cmp32_imm(JitBuf *b, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0x7100001Fu | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5));
}
static inline void e_cmp64_imm(JitBuf *b, uint32_t rn, uint32_t imm12) {
    jb_emit(b, 0xF100001Fu | ((imm12 & 0xFFFu) << 10) | ((rn & 31u) << 5));
}
static inline void e_lsr64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0xD340FC00u | ((sh & 63u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asr64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x9340FC00u | ((sh & 63u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_2(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD37EF400u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_3(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD37DF000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl64_35(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xD35D7000u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sxtw(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0x93407C00u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_sbfx64_smi(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0x93437C00u | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and32_mask_bits(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t kBits) {
    jb_emit(b, 0x12000000u | (((kBits - 1u) & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline uint32_t jit_mask_bits(uint32_t m) {
    if (m == 0u || m > 0x7FFFFFFFu || (m & (m + 1u)) != 0u) return 0u;
    uint32_t k = 0;
    while (m != 0u) { k++; m >>= 1; }
    return k;
}
static inline void e_lsr32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x53007C00u | ((sh & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asr32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x13007C00u | ((sh & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsl32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t sh) {
    jb_emit(b, 0x53000000u | (((32u - sh) & 31u) << 16) | (((31u - sh) & 31u) << 10) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_eor64_asr63(JitBuf *b, uint32_t rd, uint32_t rn) {
    jb_emit(b, 0xCA80FC00u | ((rn & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_orr64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xAA000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_orr64_lsl32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0xAA008000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and64_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_tst32_reg(JitBuf *b, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x6A00001Fu | ((rm & 31u) << 16) | ((rn & 31u) << 5));
}
static inline void e_and32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x0A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_orr32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x2A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_eor32_reg(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x4A000000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_mvn32(JitBuf *b, uint32_t rd, uint32_t rm) {
    jb_emit(b, 0x2A2003E0u | ((rm & 31u) << 16) | (rd & 31u));
}
static inline void e_lslv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02000u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_lsrv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02400u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_asrv32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x1AC02800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_and32_7(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x12000800u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_not7(JitBuf *b, uint32_t rd, uint32_t rn) { jb_emit(b, 0x121D7000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_ff(JitBuf *b, uint32_t rd, uint32_t rn)   { jb_emit(b, 0x12001C00u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_and32_ffff(JitBuf *b, uint32_t rd, uint32_t rn) { jb_emit(b, 0x12003C00u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_1(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x32000000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_2(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x321F0000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_3(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x32000400u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_orr32_4(JitBuf *b, uint32_t rd, uint32_t rn)    { jb_emit(b, 0x321E0000u | ((rn & 31u) << 5) | (rd & 31u)); }
static inline void e_tst32_0x01(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7200001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x02(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721F001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x03(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7200041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x04(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721E001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x08(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721D001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x10(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721C001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x20(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721B001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x30(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721C041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x40(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721A001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x60(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721B041Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0x80(JitBuf *b, uint32_t rn) { jb_emit(b, 0x7219001Fu | ((rn & 31u) << 5)); }
static inline void e_tst32_0xC0(JitBuf *b, uint32_t rn) { jb_emit(b, 0x721A041Fu | ((rn & 31u) << 5)); }
static inline void e_csel64(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t cond) {
    jb_emit(b, 0x9A800000u | ((rm & 31u) << 16) | ((cond & 15u) << 12) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_csel32(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm, uint32_t cond) {
    jb_emit(b, 0x1A800000u | ((rm & 31u) << 16) | ((cond & 15u) << 12) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_cset32(JitBuf *b, uint32_t rd, uint32_t cond) {
    jb_emit(b, 0x1A9F07E0u | (((cond ^ 1u) & 15u) << 12) | (rd & 31u));
}

/* Safe scaled loads/stores (clobbers x17 only if offset exceeds 12-bit scaled range) */
static inline void e_ldr64(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xF9400000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xF9400000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_str64(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xF9000000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xF9000000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_ldr32(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 3u) == 0u && (off >> 2) <= 0xFFFu) {
        jb_emit(b, 0xB9400000u | (((off >> 2) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xB9400000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_str32(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 3u) == 0u && (off >> 2) <= 0xFFFu) {
        jb_emit(b, 0xB9000000u | (((off >> 2) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xB9000000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_ldr16(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 1u) == 0u && (off >> 1) <= 0xFFFu) {
        jb_emit(b, 0x79400000u | (((off >> 1) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x79400000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_str16(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if ((off & 1u) == 0u && (off >> 1) <= 0xFFFu) {
        jb_emit(b, 0x79000000u | (((off >> 1) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x79000000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_ldr8(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if (off <= 0xFFFu) {
        jb_emit(b, 0x39400000u | ((off & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x39400000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_str8(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t off) {
    if (off <= 0xFFFu) {
        jb_emit(b, 0x39000000u | ((off & 0xFFFu) << 10) | ((rn & 31u) << 5) | (rt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0x39000000u | (17u << 5) | (rt & 31u));
    }
}
static inline void e_ldrd(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xFD400000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (dt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xFD400000u | (17u << 5) | (dt & 31u));
    }
}
static inline void e_strd(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t off) {
    if ((off & 7u) == 0u && (off >> 3) <= 0xFFFu) {
        jb_emit(b, 0xFD000000u | (((off >> 3) & 0xFFFu) << 10) | ((rn & 31u) << 5) | (dt & 31u));
    } else {
        e_imm32(b, 17, off);
        e_add64_reg(b, 17, rn, 17);
        jb_emit(b, 0xFD000000u | (17u << 5) | (dt & 31u));
    }
}
static inline void e_ldr64_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xF8607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str64_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xF8207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldr32_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldrsw_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8A07800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str32_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm) { jb_emit(b, 0xB8207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldr8_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0x38606800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_str8_idx(JitBuf *b, uint32_t rt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0x38206800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rt & 31u)); }
static inline void e_ldrd_idx(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC607800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }
static inline void e_strd_idx(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC207800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }
static inline void e_ldrd_reg(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC606800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }
static inline void e_strd_reg(JitBuf *b, uint32_t dt, uint32_t rn, uint32_t rm)  { jb_emit(b, 0xFC206800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (dt & 31u)); }

static inline void e_stp_pre(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9800000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_stp_off(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9000000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_ldp_off(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA9400000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_ldp_post(JitBuf *b, uint32_t rt1, uint32_t rt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0xA8C00000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((rt2 & 31u) << 10) | ((rn & 31u) << 5) | (rt1 & 31u));
}
static inline void e_stpd_off(JitBuf *b, uint32_t dt1, uint32_t dt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0x6D000000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((dt2 & 31u) << 10) | ((rn & 31u) << 5) | (dt1 & 31u));
}
static inline void e_ldpd_off(JitBuf *b, uint32_t dt1, uint32_t dt2, uint32_t rn, int32_t off) {
    jb_emit(b, 0x6D400000u | ((((uint32_t)(off >> 3)) & 0x7Fu) << 15) | ((dt2 & 31u) << 10) | ((rn & 31u) << 5) | (dt1 & 31u));
}

/* FP emitters */
static inline void e_fmov_d_x(JitBuf *b, uint32_t dd, uint32_t rn) { jb_emit(b, 0x9E670000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmov_x_d(JitBuf *b, uint32_t rd, uint32_t dn) { jb_emit(b, 0x9E660000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fmov_d_d(JitBuf *b, uint32_t dd, uint32_t dn) { jb_emit(b, 0x1E604000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmov_d_1(JitBuf *b, uint32_t dd)              { jb_emit(b, 0x1E6E1000u | (dd & 31u)); }
static inline void e_fadd(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E602800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fsub(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E603800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmul(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E600800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fdiv(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E601800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmax(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E604800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fmin(JitBuf *b, uint32_t dd, uint32_t dn, uint32_t dm) { jb_emit(b, 0x1E605800u | ((dm & 31u) << 16) | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fneg(JitBuf *b, uint32_t dd, uint32_t dn)              { jb_emit(b, 0x1E614000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fsqrt(JitBuf *b, uint32_t dd, uint32_t dn)             { jb_emit(b, 0x1E61C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fabs(JitBuf *b, uint32_t dd, uint32_t dn)              { jb_emit(b, 0x1E60C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintm(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E654000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintp(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E64C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_frintz(JitBuf *b, uint32_t dd, uint32_t dn)            { jb_emit(b, 0x1E65C000u | ((dn & 31u) << 5) | (dd & 31u)); }
static inline void e_fcmp(JitBuf *b, uint32_t dn, uint32_t dm)              { jb_emit(b, 0x1E602000u | ((dm & 31u) << 16) | ((dn & 31u) << 5)); }
static inline void e_fcmp0(JitBuf *b, uint32_t dn)                          { jb_emit(b, 0x1E602008u | ((dn & 31u) << 5)); }
static inline void e_scvtf_d_w(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x1E620000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_scvtf_d_x(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x9E620000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_ucvtf_d_w(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x1E630000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_ucvtf_d_x(JitBuf *b, uint32_t dd, uint32_t rn)         { jb_emit(b, 0x9E630000u | ((rn & 31u) << 5) | (dd & 31u)); }
static inline void e_fcvtzs_w_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x1E780000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fcvtzs_x_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x9E780000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fcvtzu_x_d(JitBuf *b, uint32_t rd, uint32_t dn)        { jb_emit(b, 0x9E790000u | ((dn & 31u) << 5) | (rd & 31u)); }
static inline void e_fjcvtzs(JitBuf *b, uint32_t rd, uint32_t dn)           { jb_emit(b, 0x1E7E0000u | ((dn & 31u) << 5) | (rd & 31u)); }

/* Branch & call emitters */
static inline void e_adr(JitBuf *b, uint32_t rd, int32_t byteOff) {
    uint32_t immlo = (uint32_t)byteOff & 3u;
    uint32_t immhi = ((uint32_t)byteOff >> 2) & 0x7FFFFu;
    jb_emit(b, 0x10000000u | (immlo << 29) | (immhi << 5) | (rd & 31u));
}
static inline void e_add64_lsl2(JitBuf *b, uint32_t rd, uint32_t rn, uint32_t rm) {
    jb_emit(b, 0x8B000800u | ((rm & 31u) << 16) | ((rn & 31u) << 5) | (rd & 31u));
}
static inline void e_blr(JitBuf *b, uint32_t rn) { jb_emit(b, 0xD63F0000u | ((rn & 31u) << 5)); }
static inline void e_br(JitBuf *b, uint32_t rn)  { jb_emit(b, 0xD61F0000u | ((rn & 31u) << 5)); }
static inline void e_ret(JitBuf *b)              { jb_emit(b, 0xD65F03C0u); }

static inline uint32_t e_bl_raw(JitBuf *b, int32_t disp) {
    return jb_emit(b, 0x94000000u | ((uint32_t)disp & 0x03FFFFFFu));
}
static inline uint32_t e_b_raw(JitBuf *b, int32_t disp) {
    return jb_emit(b, 0x14000000u | ((uint32_t)disp & 0x03FFFFFFu));
}
static inline uint32_t e_bcond_raw(JitBuf *b, uint32_t cond, int32_t disp) {
    return jb_emit(b, 0x54000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (cond & 15u));
}
static inline uint32_t e_cbz64_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0xB4000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbnz64_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0xB5000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbz32_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0x34000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}
static inline uint32_t e_cbnz32_raw(JitBuf *b, uint32_t rt, int32_t disp) {
    return jb_emit(b, 0x35000000u | (((uint32_t)disp & 0x7FFFFu) << 5) | (rt & 31u));
}

static inline void patch_b19_local(JitBuf *b, uint32_t srcIdx, uint32_t dstIdx) {
    if (b->oom) return;
    int32_t disp = (int32_t)dstIdx - (int32_t)srcIdx;
    b->words[srcIdx] = (b->words[srcIdx] & ~((uint32_t)0x7FFFFu << 5)) | (((uint32_t)disp & 0x7FFFFu) << 5);
}
static inline void patch_b26_local(JitBuf *b, uint32_t srcIdx, uint32_t dstIdx) {
    if (b->oom) return;
    int32_t disp = (int32_t)dstIdx - (int32_t)srcIdx;
    b->words[srcIdx] = (b->words[srcIdx] & ~0x03FFFFFFu) | ((uint32_t)disp & 0x03FFFFFFu);
}

static inline void e_call_helper(JitBuf *b, uint32_t helperOff) {
    e_ldr64(b, 16, R_HELPERS, helperOff);
    e_blr(b, 16);
    if (b->zeroX21OnHelper) e_mov64(b, 21, R_ZR);
}
static inline void e_load_reg(JitBuf *b, uint32_t rt, uint32_t regIdx)  { e_ldr64(b, rt, R_REGS, regIdx * 8u); }
static inline void e_store_reg(JitBuf *b, uint32_t rt, uint32_t regIdx) { e_str64(b, rt, R_REGS, regIdx * 8u); }
static inline void e_cmp32_val(JitBuf *b, uint32_t rn, uint32_t imm, uint32_t tmp) {
    if (imm <= 0xFFFu) { e_cmp32_imm(b, rn, imm); }
    else { e_imm32(b, tmp, imm); e_cmp32(b, rn, tmp); }
}

#endif /* CH_JIT_ACTIVE */
#endif /* CHAMOIS_JIT_INTERNAL_H */
