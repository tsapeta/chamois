/*
 * Chamois Opt-In ARM64 Tier-2 Optimizing JIT (Sources/CChamoisABI/JITTier2.c)
 * @ref LLP 0004#opt-in-arm64-runtime-jit -- Tier-2 SSA IR, multi-level inlining, SRA, and multi-frame deopt
 *
 * Strictly opt-in (compiled only on macOS/Linux ARM64 when CH_ENABLE_JIT=1; zero bytes on
 * iOS / Windows). Promotes hot Tier-1 functions into a typed SSA IR with:
 *   1. Multi-level monomorphic, 2..4-way polymorphic shape-switch, and constructor inlining
 *      (including Class.create() forwarding wrappers).
 *   2. Algebraic simplification, box/unbox elimination, and constant folding.
 *   3. Escape analysis and scalar replacement of aggregates (SRA) for non-escaping objects.
 *   4. Dominator-tree GVN, redundant guard elimination, and alias-aware load-store forwarding.
 *   5. Loop-invariant code motion (LICM) and dead code elimination (DCE).
 *   6. Whole-function linear-scan ARM64 GP + FP register allocation with ChRootBlock GC rooting.
 *   7. Exact multi-frame deoptimization with virtual object materialization via chamois_dispatch_resume.
 */

#include "JITInternal.h"

#if !CH_JIT_ACTIVE

typedef int ch_jit_tier2_unused_t;

#else /* CH_JIT_ACTIVE == 1 */

/* =========================================================================
 * Section 1: SSA IR Types, Opcodes, and Arena Structures
 * ========================================================================= */

#define T2_NONE            0xFFFFu
#define T2_MAX_NODES       3072u
#define T2_MAX_BLOCKS      512u
#define T2_MAX_EXTRA       16384u
#define T2_MAX_FS          1024u
#define T2_MAX_FS_REGS     24576u
#define T2_MAX_FS_VOBJS    512u
#define T2_MAX_VOBJ_SLOTS  12u
#define T2_MAX_INLINE_DEPTH 5u
#define T2_MAX_INL_CODE    140u
#define T2_MAX_REGS_FN     64u
#define T2_MAX_PREDS       32u
#define T2_MAX_SUCCS       32u
#define T2_MAX_SAFE_ROOTS  64u

typedef enum {
    T2_TY_VOID    = 0,
    T2_TY_ANY     = 1, /* 64-bit NaN-boxed JSValue in GP x-reg (GC root) */
    T2_TY_F64     = 2, /* unboxed IEEE-754 double in FP d-reg */
    T2_TY_I32     = 3, /* unboxed int32_t in GP w-reg */
    T2_TY_BOOL    = 4, /* unboxed 0 or 1 in GP w-reg */
    T2_TY_OBJ32   = 5, /* unboxed non-null CH_CELL_OBJECT 32-bit cage offset in GP w-reg (GC root) */
    T2_TY_VOBJ    = 6, /* scalar-replaced virtual object (zero runtime register) */
    T2_TY_UNKNOWN = 7, /* unresolved PHI type before t2_resolve_phi_types */
} T2Type;

/* Node flags */
#define T2F_DEAD       0x01u
#define T2F_PINNED     0x02u
#define T2F_DEOPT      0x04u
#define T2F_SAFEPOINT  0x08u
#define T2F_NO_WB      0x10u /* STORE_SLOT needs no write barrier (known primitive/immediate value) */
#define T2F_FRESH_OBJ  0x20u /* NEW_OBJ result (never frozen, known inlineCap) */
#define T2F_SIDE_EFF   0x40u /* modifies observable heap/VM state */

typedef enum {
    T2_NOP = 0,
    /* Constants & entry inputs */
    T2_CONST_ANY,       /* imm64 = raw JSValue */
    T2_CONST_F64,       /* imm64 = double bits */
    T2_CONST_I32,       /* imm0  = (uint32_t)int32 */
    T2_CONST_BOOL,      /* imm0  = 0 or 1 */
    T2_PARAM,           /* imm0  = param index 0..numParams-1 (ANY) */
    T2_THIS,            /* imm0  = kind (0=sloppy,1=strict,2=closure,3=newTarget) (ANY) */
    T2_PHI,             /* extraPool = pairs (predBlock, valId) */

    /* Conversions & speculative guards */
    T2_GUARD_EPOCH,     /* imm0 = expected vm->picEpoch */
    T2_GUARD_OBJ,       /* in[0]=ANY -> OBJ32 (verifies CH_CELL_OBJECT, non-null) */
    T2_GUARD_SHAPE,     /* in[0]=OBJ32, imm0=shapeId */
    T2_GUARD_SHAPE_SET, /* in[0]=OBJ32, imm0=s0, imm1=s1, imm64=(s3<<32)|s2 */
    T2_GUARD_PROTO,     /* in[0]=OBJ32, imm0=expected protoOff */
    T2_GUARD_NOT_FROZEN,/* in[0]=OBJ32, imm0=flagsMask (CH_FLAG_FROZEN | ...) */
    T2_GUARD_INLINE_CAP,/* in[0]=OBJ32, imm0=minCap (header.aux >= minCap) */
    T2_GUARD_CLOSURE_FN,/* in[0]=ANY, imm0=expectedFnId, imm1=forbidClassCtor */
    T2_GUARD_CLOSURE_ENV,/* in[0]=ANY (verified closure), imm0=expectedProtoOff */
    T2_GUARD_CL_NOPAD,  /* imm0=oldGenClOff: verifies cl.pad == 0 */
    T2_GUARD_EQ_VAL,    /* in[0]=ANY, imm64=expected raw JSValue */
    T2_UNBOX_F64,       /* in[0]=ANY -> F64 (deopts if >= CH_FIRST_TAG_BITS) */
    T2_UNBOX_I32,       /* in[0]=ANY -> I32 (deopts if not exact int32) */
    T2_F64_TO_I32,      /* in[0]=F64 -> I32 (imm0=1: JS ToInt32 wrapping, imm0=0: exact deopt) */
    T2_I32_TO_F64,      /* in[0]=I32 -> F64 (scvtf) */
    T2_U32_TO_F64,      /* in[0]=I32 -> F64 (ucvtf) */
    T2_BOX_F64,         /* in[0]=F64 -> ANY */
    T2_BOX_I32,         /* in[0]=I32 -> ANY */
    T2_BOX_BOOL,        /* in[0]=BOOL -> ANY */
    T2_BOX_OBJ32,       /* in[0]=OBJ32 -> ANY */
    T2_TO_BOOL,         /* in[0]=ANY/F64/I32/BOOL/OBJ32 -> BOOL */
    T2_NOT_BOOL,        /* in[0]=BOOL -> BOOL */
    T2_CTOR_RET,        /* in[0]=ANY retVal, in[1]=OBJ32 inst -> ANY */
    T2_DEOPT,           /* unconditional deopt at frameState */

    /* Arithmetic, bitwise, comparisons */
    T2_FADD,            /* in[0], in[1] F64 -> F64 */
    T2_FSUB,
    T2_FMUL,
    T2_FDIV,
    T2_FNEG,            /* in[0] F64 -> F64 */
    T2_FSQRT,           /* in[0] F64 -> F64 */
    T2_FABS,
    T2_FFLOOR,
    T2_FCEIL,
    T2_FTRUNC,
    T2_BIT_AND,         /* in[0], in[1] I32 -> I32 */
    T2_BIT_OR,
    T2_BIT_XOR,
    T2_SHL,
    T2_SHR,
    T2_USHR,            /* in[0], in[1] I32 -> I32 (raw uint32 bits, followed by U32_TO_F64) */
    T2_BIT_NOT,         /* in[0] I32 -> I32 */
    T2_FCMP,            /* in[0], in[1] F64, imm0=CH_OP_LT..STRICT_NEQ -> BOOL */
    T2_ICMP,            /* in[0], in[1] I32, imm0=CH_OP_LT..STRICT_NEQ -> BOOL */
    T2_OCMP,            /* in[0], in[1] OBJ32, imm0=CH_OP_EQ/NEQ/STRICT_EQ/STRICT_NEQ -> BOOL */
    T2_IS_NULLISH,      /* in[0] ANY, imm0=negate (0: ==null, 1: !=null) -> BOOL */
    T2_ANY_STRICT_EQ,   /* in[0], in[1] ANY, imm0=negate -> BOOL (safepoint for strings/bigints) */
    T2_GENERIC_ADD,     /* in[0], in[1] ANY -> ANY (safepoint) */
    T2_GENERIC_CONCAT3, /* in[0], in[1], in[2] ANY -> ANY (safepoint) */
    T2_GENERIC_BINOP,   /* in[0], in[1] ANY, imm0=op -> ANY (safepoint) */
    T2_GENERIC_UNOP,    /* in[0] ANY, imm0=op -> ANY (safepoint) */
    T2_GENERIC_CMP,     /* in[0], in[1] ANY, imm0=op -> BOOL (safepoint) */

    /* Objects, properties, globals, upvalues, arrays */
    T2_NEW_OBJ,         /* in[0]=proto(ANY/OBJ32/T2_NONE), imm0=cap, imm1=initShape, imm64=constProtoOff -> OBJ32 (safepoint on OOM) */
    T2_LOAD_SLOT,       /* in[0]=OBJ32, imm0=slot, imm1=globalAtom -> ANY */
    T2_LOAD_SLOT_F64,   /* in[0]=OBJ32, imm0=slot, imm1=globalAtom, fs -> F64 (deopts if non-number) */
    T2_LOAD_SLOT_OBJ,   /* in[0]=OBJ32, imm0=slot, imm1=globalAtom, fs -> OBJ32 (deopts if non-object/null) */
    T2_LOAD_OVF_SLOT,   /* in[0]=OBJ32, imm0=ovfIdx, imm1=globalAtom -> ANY */
    T2_LOAD_HOLDER_SLOT,/* imm0=oldGenHolderOff, imm1=slot (bit31=ovf) -> ANY */
    T2_LOAD_CLOSURE_PROTO, /* in[0]=ANY (closure) -> OBJ32 (cl.env) (deopts if non-ctor/empty) */
    T2_LOAD_FN_OWN_SLOT,   /* in[0]=ANY (closure), imm0=slot, imm1=expectedPadShape -> ANY (deopts) */
    T2_GUARD_ARRAY_PROTO,  /* in[0]=ANY, imm0=expectedProtoOff, imm1=expectedProtoShape -> VOID (deopts) */
    T2_GUARD_FN_PROTO,     /* in[0]=ANY(cl), imm0=holderOff, imm1=expectedShape, imm64=isFnProto(1)/isClProto(0) -> VOID (deopts) */
    T2_STORE_SLOT,      /* in[0]=OBJ32, in[1]=val(ANY/F64/I32/BOOL/OBJ32), imm0=slot, imm1=0, imm64=globalAtom (safepoint on boxDouble OOM) */
    T2_STORE_SLOT_ADD,  /* in[0]=OBJ32, in[1]=val, imm0=slot, imm1=newShapeId, imm64=globalAtom */
    T2_GET_PROP_GENERIC,/* in[0]=ANY, imm0=localAtom, imm64=icPtr -> ANY (safepoint) */
    T2_SET_PROP_GENERIC,/* in[0]=ANY, in[1]=ANY, imm0=rawAtom, imm64=icPtr (safepoint) */
    T2_LOAD_GLOBAL,     /* imm0=slot|(ovf<<31)|(lex<<30), imm1=shapeId -> ANY */
    T2_GET_GLOBAL_GENERIC, /* imm0=localAtom, imm64=icPtr -> ANY (safepoint) */
    T2_SET_GLOBAL_GENERIC, /* in[0]=ANY, imm0=localAtom, imm64=icPtr (safepoint) */
    T2_LOAD_STR,        /* imm0=strIdx, imm1=ownerFnId -> ANY (safepoint on cold) */
    T2_GET_UPVAL,       /* in[0]=closure(ANY or T2_NONE for root fp->closure), imm0=uvIdx -> ANY */
    T2_LOAD_CELL,       /* in[0]=ANY -> ANY (deopts/throws on TDZ) */
    T2_STORE_CELL,      /* in[0]=ANY, in[1]=ANY, imm0=checkTdz (safepoint) */
    T2_NEW_CELL,        /* in[0]=ANY -> ANY (safepoint) */
    T2_NEW_CLOSURE,     /* imm0=bx, imm1=ownerFnId -> ANY (safepoint) */
    T2_SET_CL_UPVAL,    /* in[0]=ANY cl, in[1]=ANY val, imm0=idx (safepoint) */
    T2_NEW_ARRAY,       /* imm0=len, imm1=elemKind -> ANY (safepoint) */
    T2_NEW_OBJ_BUF,     /* imm0=tplIdx, imm1=ownerFnId -> ANY (safepoint) */
    T2_NEW_ARR_BUF,     /* imm0=tplIdx, imm1=ownerFnId -> ANY (safepoint) */
    T2_GET_ELEM,        /* in[0]=ANY obj, in[1]=ANY/F64/I32 key -> ANY (safepoint) */
    T2_SET_ELEM,        /* in[0]=ANY obj, in[1]=ANY/F64/I32 key, in[2]=ANY/F64/I32 val (safepoint) */
    T2_GET_LENGTH,      /* in[0]=ANY -> ANY (safepoint) */
    T2_ARRAY_PUSH,      /* in[0]=ANY arr, in[1]=ANY val (safepoint) */
    T2_TYPEOF,          /* in[0]=ANY -> ANY */
    T2_INSTANCEOF,      /* in[0]=ANY, in[1]=ANY -> ANY (safepoint) */
    T2_SET_PROTO,       /* in[0]=ANY, in[1]=ANY (safepoint) */
    T2_SUPER_INIT,      /* in[0]=ANY, in[1]=ANY -> ANY (safepoint) */

    /* Calls & Control Flow */
    T2_CALL,            /* in[0]=callee(ANY), in[1]=thisVal(ANY/T2_NONE), extraPool=args[0..argc-1], imm0=argc, imm1=hintFnId -> ANY (safepoint) */
    T2_CALL_METHOD,     /* in[0]=thisVal(ANY), extraPool=args[0..argc-1], imm0=argc, imm1=atomId|(dead<<31), imm64=icPtr -> ANY (safepoint) */
    T2_CONSTRUCT,       /* in[0]=ctor(ANY), extraPool=args[0..argc-1], imm0=argc -> ANY (safepoint) */
    T2_LOOP_CHECK,      /* backedge fuel + debugger check (deopts on debugger, inline fuel tick) */
    T2_JUMP,            /* imm0=targetBlock */
    T2_BRANCH,          /* in[0]=BOOL, imm0=trueBlock, imm1=falseBlock */
    T2_SWITCH_SHAPE,    /* in[0]=OBJ32, extraPool=triples(shapeId, protoOff, targetBlock), imm0=defaultBlock, imm1=numCases */
    T2_SWITCH_INT,      /* in[0]=ANY, imm0=minVal, imm1=range, extraPool=targetBlocks[0..range] */
    T2_RETURN,          /* in[0]=ANY/F64/I32/BOOL/OBJ32 */
    T2_THROW,           /* in[0]=ANY */
} T2Op;

typedef struct {
    uint16_t op;
    uint8_t  type;
    uint8_t  flags;
    uint16_t block;
    uint16_t frameState;
    uint16_t in[3];
    uint16_t extraOff;
    uint16_t extraLen;
    uint16_t prevInBlock;
    uint16_t nextInBlock;
    uint32_t imm0;
    uint32_t imm1;
    uint64_t imm64;
} T2Node;

typedef struct {
    uint16_t head;
    uint16_t tail;
    uint16_t preds[T2_MAX_PREDS];
    uint16_t numPreds;
    uint16_t succs[T2_MAX_SUCCS];
    uint16_t numSuccs;
    uint16_t idom;
    uint16_t domChild;
    uint16_t domSibling;
    uint16_t rpoIdx;
    uint16_t loopHeader;
    uint16_t exitFrameState;
    uint8_t  loopDepth;
    uint8_t  isLoopHeader;
    uint8_t  reachable;
} T2Block;

typedef struct {
    uint8_t  jsReg;
    uint8_t  pad;
    uint16_t nodeId;
} T2FsReg;

typedef struct {
    uint16_t vobjNodeId;
    uint16_t protoNodeId; /* T2_NONE -> vm->objectProto (or constProtoOff if non-zero) */
    uint32_t constProtoOff;
    uint32_t shapeId;
    uint16_t inlineCap;
    uint16_t numSlots;
    uint16_t slotNodes[T2_MAX_VOBJ_SLOTS];
} T2FsVObj;

typedef struct {
    uint32_t fnId;
    uint32_t pc;
    uint16_t parentState;
    uint16_t callSiteDstReg;
    uint32_t parentResumePc;
    uint16_t thisValNode;   /* T2_NONE for root frame */
    uint16_t closureNode;   /* T2_NONE for root frame */
    uint16_t newTargetNode; /* T2_NONE unless isCtor */
    uint16_t argc;
    uint8_t  isCtor;
    uint8_t  numLiveRegs;
    uint16_t numVObjs;
    uint32_t liveOff;       /* offset into T2Func.fsRegs */
    uint32_t vobjOff;       /* offset into T2Func.fsVObjs */
} T2FrameState;

/* Linear-scan register assignment per SSA node */
#define T2_LOC_NONE   0u
#define T2_LOC_GP     1u /* physReg in 0..30 */
#define T2_LOC_FP     2u /* physReg in 0..31 */
#define T2_LOC_SPILL  3u /* spillSlot in [sp, spillBaseOff + slot*8] */
#define T2_LOC_VOBJ   4u /* virtual object (no runtime storage) */

typedef struct {
    uint8_t  kind;
    uint8_t  physReg;
    uint16_t spillSlot; /* also used when caller-saved reg crosses a safepoint */
    uint8_t  hasSpill;
    uint8_t  crossesSafepoint;
    uint16_t startPos;
    uint16_t endPos;
} T2RegAssign;

typedef struct {
    ChVmState *vm;
    uint32_t rootFnId;
    uint32_t maxInlineDepth;
    uint32_t maxTotalInlineRegs;
    uint32_t bakedEpoch;
    int      fail;

    T2Node       *nodes;
    uint32_t      numNodes;
    T2Block      *blocks;
    uint32_t      numBlocks;
    uint32_t     *extraPool;
    uint32_t      extraLen;
    T2FrameState *frameStates;
    uint32_t      numFrameStates;
    T2FsReg      *fsRegs;
    uint32_t      numFsRegs;
    T2FsVObj     *fsVObjs;
    uint32_t      numFsVObjs;

    uint16_t     *rpoOrder;
    uint32_t      rpoCount;
    T2RegAssign  *assign;
    uint32_t      numSpillSlots;
    uint32_t      usedCalleeGpMask; /* bits for x21, x24, x25 */
    uint32_t      usedCalleeFpMask; /* bits for d8..d15 */
    uint32_t      maxSafeRoots;
} T2Func;

static T2Func *t2_func_alloc(ChVmState *vm, uint32_t rootFnId) {
    T2Func *f = (T2Func *)calloc(1, sizeof(T2Func));
    if (!f) return NULL;
    f->vm = vm;
    f->rootFnId = rootFnId;
    f->bakedEpoch = vm->picEpoch;
    f->nodes = (T2Node *)calloc(T2_MAX_NODES, sizeof(T2Node));
    f->blocks = (T2Block *)calloc(T2_MAX_BLOCKS, sizeof(T2Block));
    f->extraPool = (uint32_t *)malloc(T2_MAX_EXTRA * sizeof(uint32_t));
    f->frameStates = (T2FrameState *)calloc(T2_MAX_FS, sizeof(T2FrameState));
    f->fsRegs = (T2FsReg *)malloc(T2_MAX_FS_REGS * sizeof(T2FsReg));
    f->fsVObjs = (T2FsVObj *)calloc(T2_MAX_FS_VOBJS, sizeof(T2FsVObj));
    f->rpoOrder = (uint16_t *)malloc(T2_MAX_BLOCKS * sizeof(uint16_t));
    f->assign = (T2RegAssign *)calloc(T2_MAX_NODES, sizeof(T2RegAssign));
    if (!f->nodes || !f->blocks || !f->extraPool || !f->frameStates ||
        !f->fsRegs || !f->fsVObjs || !f->rpoOrder || !f->assign) {
        free(f->nodes); free(f->blocks); free(f->extraPool); free(f->frameStates);
        free(f->fsRegs); free(f->fsVObjs); free(f->rpoOrder); free(f->assign);
        free(f);
        return NULL;
    }
    return f;
}

static void t2_func_free(T2Func *f) {
    if (!f) return;
    free(f->nodes);
    free(f->blocks);
    free(f->extraPool);
    free(f->frameStates);
    free(f->fsRegs);
    free(f->fsVObjs);
    free(f->rpoOrder);
    free(f->assign);
    free(f);
}

static uint16_t t2_new_block(T2Func *f) {
    if (f->fail || f->numBlocks >= T2_MAX_BLOCKS) { f->fail = 1; return 0; }
    uint16_t id = (uint16_t)f->numBlocks++;
    T2Block *b = &f->blocks[id];
    memset(b, 0, sizeof(*b));
    b->head = T2_NONE;
    b->tail = T2_NONE;
    b->idom = T2_NONE;
    b->domChild = T2_NONE;
    b->domSibling = T2_NONE;
    b->loopHeader = T2_NONE;
    b->exitFrameState = T2_NONE;
    return id;
}

static void t2_add_edge(T2Func *f, uint16_t from, uint16_t to) {
    if (f->fail) return;
    T2Block *bf = &f->blocks[from];
    T2Block *bt = &f->blocks[to];
    for (uint16_t i = 0; i < bf->numSuccs; i++) {
        if (bf->succs[i] == to) return;
    }
    if (bf->numSuccs >= T2_MAX_SUCCS || bt->numPreds >= T2_MAX_PREDS) {
        f->fail = 1;
        return;
    }
    bf->succs[bf->numSuccs++] = to;
    bt->preds[bt->numPreds++] = from;
}

static uint16_t t2_alloc_node(T2Func *f, uint16_t op, uint8_t type, uint8_t flags, uint16_t fs) {
    if (f->fail || f->numNodes >= T2_MAX_NODES) { f->fail = 1; return 0; }
    uint16_t id = (uint16_t)f->numNodes++;
    T2Node *n = &f->nodes[id];
    memset(n, 0, sizeof(*n));
    n->op = op;
    n->type = type;
    n->flags = flags;
    n->block = T2_NONE;
    n->frameState = fs;
    n->in[0] = T2_NONE;
    n->in[1] = T2_NONE;
    n->in[2] = T2_NONE;
    n->prevInBlock = T2_NONE;
    n->nextInBlock = T2_NONE;
    return id;
}

static void t2_append_node(T2Func *f, uint16_t bb, uint16_t nid) {
    if (f->fail) return;
    T2Block *b = &f->blocks[bb];
    T2Node *n = &f->nodes[nid];
    n->block = bb;
    n->prevInBlock = b->tail;
    n->nextInBlock = T2_NONE;
    if (b->tail != T2_NONE) f->nodes[b->tail].nextInBlock = nid;
    else b->head = nid;
    b->tail = nid;
}

static void t2_prepend_node(T2Func *f, uint16_t bb, uint16_t nid) {
    if (f->fail) return;
    T2Block *b = &f->blocks[bb];
    T2Node *n = &f->nodes[nid];
    n->block = bb;
    n->prevInBlock = T2_NONE;
    n->nextInBlock = b->head;
    if (b->head != T2_NONE) f->nodes[b->head].prevInBlock = nid;
    else b->tail = nid;
    b->head = nid;
}

static void t2_insert_before(T2Func *f, uint16_t bb, uint16_t beforeId, uint16_t nid) {
    if (f->fail) return;
    if (beforeId == T2_NONE) { t2_append_node(f, bb, nid); return; }
    T2Block *b = &f->blocks[bb];
    T2Node *bn = &f->nodes[beforeId];
    T2Node *n = &f->nodes[nid];
    n->block = bb;
    n->nextInBlock = beforeId;
    n->prevInBlock = bn->prevInBlock;
    if (bn->prevInBlock != T2_NONE) f->nodes[bn->prevInBlock].nextInBlock = nid;
    else b->head = nid;
    bn->prevInBlock = nid;
}

static void t2_unlink_node(T2Func *f, uint16_t nid) {
    T2Node *n = &f->nodes[nid];
    if (n->block == T2_NONE) return;
    T2Block *b = &f->blocks[n->block];
    if (n->prevInBlock != T2_NONE) f->nodes[n->prevInBlock].nextInBlock = n->nextInBlock;
    else b->head = n->nextInBlock;
    if (n->nextInBlock != T2_NONE) f->nodes[n->nextInBlock].prevInBlock = n->prevInBlock;
    else b->tail = n->prevInBlock;
    n->prevInBlock = T2_NONE;
    n->nextInBlock = T2_NONE;
    n->block = T2_NONE;
}

static uint16_t t2_alloc_extra(T2Func *f, uint32_t count) {
    if (f->fail || f->extraLen + count > T2_MAX_EXTRA) { f->fail = 1; return 0; }
    uint16_t off = (uint16_t)f->extraLen;
    f->extraLen += count;
    return off;
}

static inline int t2_is_terminator(uint16_t op) {
    return op == T2_JUMP || op == T2_BRANCH || op == T2_SWITCH_SHAPE ||
           op == T2_SWITCH_INT || op == T2_RETURN || op == T2_THROW || op == T2_DEOPT;
}

static inline int t2_type_is_gc_root(uint8_t ty) {
    return ty == T2_TY_ANY || ty == T2_TY_OBJ32;
}

static inline uint16_t t2_emit(T2Func *f, uint16_t bb, uint16_t op, uint8_t type, uint8_t flags, uint16_t fs) {
    uint16_t id = t2_alloc_node(f, op, type, flags, fs);
    if (!f->fail) t2_append_node(f, bb, id);
    return id;
}

/* =========================================================================
 * Section 2: Compact Runtime Deopt Metadata & Multi-Frame Deopt Handler
 * ========================================================================= */

#define T2_DLOC_CONST_ANY  0u
#define T2_DLOC_GP_ANY     1u
#define T2_DLOC_GP_I32     2u
#define T2_DLOC_GP_BOOL    3u
#define T2_DLOC_GP_OBJ32   4u
#define T2_DLOC_FP_F64     5u
#define T2_DLOC_SPILL_ANY  6u
#define T2_DLOC_SPILL_I32  7u
#define T2_DLOC_SPILL_BOOL 8u
#define T2_DLOC_SPILL_OBJ32 9u
#define T2_DLOC_SPILL_F64  10u
#define T2_DLOC_VOBJ_REF   11u /* idx into this deopt point's materialized vobjs */
#define T2_DLOC_ROOT_THIS  12u
#define T2_DLOC_ROOT_CL    13u

typedef struct {
    uint8_t  kind;
    uint8_t  regOrIdx;
    uint16_t spillOrVObj;
    uint64_t constVal;
} T2DeoptLoc;

typedef struct {
    uint8_t    jsReg;
    uint8_t    pad[3];
    T2DeoptLoc loc;
} T2DeoptRegEntry;

typedef struct {
    uint32_t   constProtoOff;
    uint32_t   shapeId;
    uint16_t   inlineCap;
    uint16_t   numSlots;
    uint32_t   slotsOff; /* offset into T2DeoptMeta.vobjSlots */
    T2DeoptLoc protoLoc;
} T2DeoptVObjDesc;

typedef struct {
    uint32_t   fnId;
    uint32_t   pc;
    uint32_t   parentResumePc;
    uint16_t   callSiteDstReg;
    uint16_t   argc;
    uint8_t    isCtor;
    uint8_t    numRegs;
    uint16_t   pad;
    uint32_t   regsOff;      /* offset into T2DeoptMeta.regEntries */
    T2DeoptLoc thisLoc;
    T2DeoptLoc closureLoc;
    T2DeoptLoc newTargetLoc;
} T2DeoptFrameDesc;

typedef struct {
    uint32_t framesOff; /* ordered outermost (root, index 0) .. innermost (depth-1) */
    uint16_t numFrames;
    uint16_t numVObjs;
    uint32_t vobjsOff;
} T2DeoptPointDesc;

typedef struct {
    uint32_t          rootFnId;
    uint32_t          spillBaseOff;
    uint32_t          numPoints;
    uint32_t          numFrames;
    uint32_t          numRegEntries;
    uint32_t          numVObjs;
    uint32_t          numVObjSlots;
    uint32_t          bakedEpoch;
    uint8_t          *t2CodePtr;
    T2DeoptPointDesc *points;
    T2DeoptFrameDesc *frames;
    T2DeoptRegEntry  *regEntries;
    T2DeoptVObjDesc  *vobjs;
    T2DeoptLoc       *vobjSlots;
} T2DeoptMeta;

static uint64_t t2_deopt_read_loc_noalloc(
    const ChCallFrame *rootFp,
    const uint64_t *gpRegs,
    const uint64_t *fpRegs,
    const uint64_t *spillBase,
    const T2DeoptLoc *loc
) {
    switch (loc->kind) {
        case T2_DLOC_CONST_ANY:   return loc->constVal;
        case T2_DLOC_GP_ANY:      return gpRegs[loc->regOrIdx];
        case T2_DLOC_GP_I32:      return ch_f64_to_u64_nonan((double)(int32_t)(uint32_t)gpRegs[loc->regOrIdx]);
        case T2_DLOC_GP_BOOL:     return (gpRegs[loc->regOrIdx] & 1u) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        case T2_DLOC_GP_OBJ32:    return CH_PTAG_OBJECT | (uint64_t)(uint32_t)gpRegs[loc->regOrIdx];
        case T2_DLOC_FP_F64:      return fpRegs[loc->regOrIdx];
        case T2_DLOC_SPILL_ANY:   return spillBase[loc->spillOrVObj];
        case T2_DLOC_SPILL_I32:   return ch_f64_to_u64_nonan((double)(int32_t)(uint32_t)spillBase[loc->spillOrVObj]);
        case T2_DLOC_SPILL_BOOL:  return (spillBase[loc->spillOrVObj] & 1u) ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        case T2_DLOC_SPILL_OBJ32: return CH_PTAG_OBJECT | (uint64_t)(uint32_t)spillBase[loc->spillOrVObj];
        case T2_DLOC_SPILL_F64:   return spillBase[loc->spillOrVObj];
        case T2_DLOC_ROOT_THIS:   return rootFp->thisVal;
        case T2_DLOC_ROOT_CL:     return CH_PTAG_CLOSURE | (uint64_t)rootFp->closure;
        default:                  return CH_ETAG_UNDEFINED;
    }
}

/* Exact multi-frame OSR deoptimization handler called from t2DeoptTrampoline.
 * Materializes any scalar-replaced virtual objects (GC-rooted via ChRootBlock),
 * reconstructs rootFp .. rootFp + (numFrames - 1), and resumes in the interpreter
 * via chamois_dispatch_resume at the exact failing bytecode PC. */
int32_t chamois_jit_tier2_deopt(
    ChVmState *vm, ChCallFrame *fp,
    const uint64_t *gpRegs, const uint64_t *fpRegs,
    const uint64_t *spillBaseBytes, const void *metaPtr,
    uint32_t deoptId, uint64_t *outRet
) {
    const T2DeoptMeta *meta = (const T2DeoptMeta *)metaPtr;
    const uint64_t *spillBase = (const uint64_t *)((const uint8_t *)spillBaseBytes + meta->spillBaseOff);
    const T2DeoptPointDesc *pt = &meta->points[deoptId];
    const uint32_t numFrames = pt->numFrames;
    const uint32_t numVObjs = pt->numVObjs;

    /* Count total GC-rooted JSValues needed during materialization & frame setup:
     *   [0 .. numVObjs-1]                  : materialized virtual object JSValues
     *   [numVObjs .. +vobjProto/Slots]     : virtual object protos + slot values
     *   [... + frame this/cl/nt + regs]    : frame metadata & live JS registers */
    uint32_t totalSlots = numVObjs;
    for (uint32_t v = 0; v < numVObjs; v++) {
        totalSlots += 1u + meta->vobjs[pt->vobjsOff + v].numSlots;
    }
    for (uint32_t fi = 0; fi < numFrames; fi++) {
        totalSlots += 3u + meta->frames[pt->framesOff + fi].numRegs;
    }

    uint64_t stackRoots[256];
    uint64_t *roots = (totalSlots <= 256u) ? stackRoots : (uint64_t *)malloc((size_t)totalSlots * sizeof(uint64_t));
    if (!roots) return CH_DISPATCH_OOM;

    /* Step 1: Read ALL non-virtual scalar/heap values into roots[] BEFORE any allocation! */
    for (uint32_t v = 0; v < numVObjs; v++) roots[v] = CH_ETAG_UNDEFINED;
    uint32_t cur = numVObjs;
    uint32_t vobjBaseIdx[64];
    for (uint32_t v = 0; v < numVObjs; v++) {
        const T2DeoptVObjDesc *vd = &meta->vobjs[pt->vobjsOff + v];
        vobjBaseIdx[v] = cur;
        if (vd->constProtoOff != 0u) {
            roots[cur++] = CH_PTAG_OBJECT | (uint64_t)vd->constProtoOff;
        } else if (vd->protoLoc.kind == T2_DLOC_VOBJ_REF) {
            roots[cur++] = CH_ETAG_UNDEFINED; /* filled after vobj alloc */
        } else {
            roots[cur++] = t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, &vd->protoLoc);
        }
        for (uint32_t s = 0; s < vd->numSlots; s++) {
            const T2DeoptLoc *sl = &meta->vobjSlots[vd->slotsOff + s];
            if (sl->kind == T2_DLOC_VOBJ_REF) {
                roots[cur++] = CH_ETAG_UNDEFINED;
            } else {
                roots[cur++] = t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, sl);
            }
        }
    }
    uint32_t frameBaseIdx[T2_MAX_INLINE_DEPTH + 2u];
    for (uint32_t fi = 0; fi < numFrames; fi++) {
        const T2DeoptFrameDesc *fd = &meta->frames[pt->framesOff + fi];
        frameBaseIdx[fi] = cur;
        roots[cur++] = (fd->thisLoc.kind == T2_DLOC_VOBJ_REF)
            ? CH_ETAG_UNDEFINED : t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, &fd->thisLoc);
        roots[cur++] = (fd->closureLoc.kind == T2_DLOC_VOBJ_REF)
            ? CH_ETAG_UNDEFINED : t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, &fd->closureLoc);
        roots[cur++] = (fd->newTargetLoc.kind == T2_DLOC_VOBJ_REF)
            ? CH_ETAG_UNDEFINED : t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, &fd->newTargetLoc);
        for (uint32_t r = 0; r < fd->numRegs; r++) {
            const T2DeoptLoc *rl = &meta->regEntries[fd->regsOff + r].loc;
            roots[cur++] = (rl->kind == T2_DLOC_VOBJ_REF)
                ? CH_ETAG_UNDEFINED : t2_deopt_read_loc_noalloc(fp, gpRegs, fpRegs, spillBase, rl);
        }
    }

    /* Step 2: Materialize virtual objects while ALL live values are GC-rooted on cRootChain! */
    if (numVObjs > 0u) {
        /* Temporarily mask rootFp->regs so GC won't scan stale uninitialized slots during materialization. */
        uint32_t savedPad = fp->pad;
        fp->pad = CH_FRAME_LIVE_MASK_FLAG;
        vm->fp = fp;
        ChRootBlock rb = { vm->cRootChain, roots, totalSlots, 0u };
        vm->cRootChain = &rb;

        int32_t matSt = CH_DISPATCH_OK;
        /* Pass 2a: Allocate all virtual objects with shapeId = 0 and CH_SV_UNDEFINED slots first */
        for (uint32_t v = 0; v < numVObjs; v++) {
            const T2DeoptVObjDesc *vd = &meta->vobjs[pt->vobjsOff + v];
            uint64_t objVal = CH_ETAG_UNDEFINED;
            if (!ch_new_object_fast(vm, vd->inlineCap, &objVal)) {
                matSt = ch_slow_new_object(vm, vd->inlineCap, &objVal);
                if (matSt != CH_DISPATCH_OK) break;
            }
            roots[v] = objVal;
        }
        /* Pass 2b: Set prototypes, fill all slots (boxing doubles if needed), then stamp final shapeId */
        if (matSt == CH_DISPATCH_OK) {
            for (uint32_t v = 0; v < numVObjs; v++) {
                const T2DeoptVObjDesc *vd = &meta->vobjs[pt->vobjsOff + v];
                uint32_t vBase = vobjBaseIdx[v];
                uint64_t protoVal = (vd->protoLoc.kind == T2_DLOC_VOBJ_REF)
                    ? roots[vd->protoLoc.spillOrVObj] : roots[vBase];
                if (ch_is_object(protoVal)) {
                    uint32_t objOff = ch_as_ptr(roots[v]);
                    uint32_t protoOff = ch_as_ptr(protoVal);
                    memcpy(vm->cageBase + objOff + offsetof(ChObjectCell, proto), &protoOff, 4);
                    ch_check_write_barrier(vm, objOff, protoOff);
                }
                for (uint32_t s = 0; s < vd->numSlots; s++) {
                    const T2DeoptLoc *sl = &meta->vobjSlots[vd->slotsOff + s];
                    uint64_t sval = (sl->kind == T2_DLOC_VOBJ_REF)
                        ? roots[sl->spillOrVObj] : roots[vBase + 1u + s];
                    uint32_t sv = CH_SV_UNDEFINED;
                    if (!ch_try_pack_sv_fast(vm, sval, &sv)) {
                        matSt = ch_slow_box_double(vm, ch_u64_to_f64(sval), &sv);
                        if (matSt != CH_DISPATCH_OK) break;
                    }
                    uint32_t objOff = ch_as_ptr(roots[v]);
                    memcpy(vm->cageBase + objOff + sizeof(ChObjectCell) + (size_t)s * 4u, &sv, 4);
                    ch_check_write_barrier(vm, objOff, sv);
                }
                if (matSt != CH_DISPATCH_OK) break;
                uint32_t objOff = ch_as_ptr(roots[v]);
                memcpy(vm->cageBase + objOff + offsetof(ChCellHeader, extra), &vd->shapeId, 4);
            }
        }
        vm->cRootChain = rb.prev;
        fp->pad = savedPad;
        if (matSt != CH_DISPATCH_OK) {
            if (roots != stackRoots) free(roots);
            return matSt;
        }
    }

    /* Step 3: Reconstruct rootFp .. rootFp + (numFrames - 1) for interpreter resume! */
    for (uint32_t fi = 0; fi < numFrames; fi++) {
        const T2DeoptFrameDesc *fd = &meta->frames[pt->framesOff + fi];
        ChCallFrame *fk = fp + fi;
        const ChFuncMeta *fmk = &vm->funcs[fd->fnId];
        uint32_t fBase = frameBaseIdx[fi];
        uint64_t *rBase = (fi == 0u)
            ? fp->regs
            : ((fk - 1)->regs + vm->funcs[(fk - 1)->fnId].numRegs);
        if (fi > 0u) {
            const ChFuncMeta *pfm = &vm->funcs[(fk - 1)->fnId];
            uint64_t thisVal = (fd->thisLoc.kind == T2_DLOC_VOBJ_REF)
                ? roots[fd->thisLoc.spillOrVObj] : roots[fBase];
            uint64_t clVal = (fd->closureLoc.kind == T2_DLOC_VOBJ_REF)
                ? roots[fd->closureLoc.spillOrVObj] : roots[fBase + 1u];
            uint64_t ntVal = (fd->newTargetLoc.kind == T2_DLOC_VOBJ_REF)
                ? roots[fd->newTargetLoc.spillOrVObj] : roots[fBase + 2u];
            fk->savedIp = pfm->code + fd->parentResumePc;
            fk->savedIcs = pfm->ics;
            fk->regs = rBase;
            fk->argPtr = rBase;
            fk->fnId = fd->fnId;
            fk->closure = ch_as_ptr(clVal);
            fk->thisVal = thisVal;
            fk->newTarget = fd->isCtor ? ntVal : CH_ETAG_UNDEFINED;
            fk->argc = fd->argc;
            fk->dstReg = (uint8_t)fd->callSiteDstReg;
            fk->tryDepth = 0u;
            fk->pad = 0u;
        } else {
            fk->pad = 0u;
        }
        /* Fill all numRegs with undefined, then write exact live register values */
        for (uint32_t r = 0; r < fmk->numRegs; r++) {
            rBase[r] = CH_ETAG_UNDEFINED;
        }
        for (uint32_t r = 0; r < fd->numRegs; r++) {
            const T2DeoptRegEntry *re = &meta->regEntries[fd->regsOff + r];
            uint64_t rv = (re->loc.kind == T2_DLOC_VOBJ_REF)
                ? roots[re->loc.spillOrVObj] : roots[fBase + 3u + r];
            rBase[re->jsReg] = rv;
        }
    }

    const T2DeoptFrameDesc *innerFd = &meta->frames[pt->framesOff + numFrames - 1u];
    ChCallFrame *innerFp = fp + (numFrames - 1u);
    const uint32_t *startIp = vm->funcs[innerFd->fnId].code + innerFd->pc;

    if (roots != stackRoots) free(roots);

    /* Step 4: Resume interpreter execution cleanly until stopFp (root fp) returns or unwinds! */
    int32_t st = chamois_dispatch_resume(vm, fp, innerFp, startIp, outRet);

    /* Step 5: Deopt feedback after interpreter completes (so PICs are now updated!).
     * Never penalize debugger-triggered deopts, major-GC epoch bumps, or already-superseded
     * stack frames unwinding after an inner frame already recompiled this function. */
    if ((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) == 0u && vm->jitState != NULL) {
        ChJitState *jst = (ChJitState *)vm->jitState;
        uint32_t rfn = meta->rootFnId;
        if (rfn < jst->hotnessCap && jst->t2State[rfn] == CH_T2_STATE_ACTIVE) {
            uint8_t *curCode = NULL;
            memcpy(&curCode, &vm->funcs[rfn].aotFn, sizeof(curCode));
            if (meta->t2CodePtr == NULL || curCode == meta->t2CodePtr) {
                if (vm->picEpoch != meta->bakedEpoch) {
                    /* Epoch changed (e.g. major GC relocated old-gen prototypes/strings): recompile
                     * immediately with the new epoch without penalizing t2DeoptCount or t2RecompCount! */
                    if (jst->compileDepth == 0u) {
                        uint8_t *oldT2 = meta->t2CodePtr;
                        if (chamois_jit_tier2_compile(vm, rfn) && oldT2 != NULL) {
                            uint8_t *newT2 = NULL;
                            memcpy(&newT2, &vm->funcs[rfn].aotFn, sizeof(newT2));
                            ch_jit_patch_entry_jmp(oldT2, newT2);
                        }
                    }
                } else {
                    uint16_t dc = ++jst->t2DeoptCount[rfn];
                    if ((dc == 3u || dc == 6u) && jst->t2RecompCount[rfn] < 2u && jst->compileDepth == 0u) {
                        /* Recompile Tier-2 with newly warmed PICs (supports up to 2 cold polymorphic sites!) */
                        jst->t2RecompCount[rfn]++;
                        uint8_t *oldT2 = meta->t2CodePtr;
                        if (chamois_jit_tier2_compile(vm, rfn) && oldT2 != NULL) {
                            uint8_t *newT2 = NULL;
                            memcpy(&newT2, &vm->funcs[rfn].aotFn, sizeof(newT2));
                            ch_jit_patch_entry_jmp(oldT2, newT2);
                        }
                    } else if (dc >= 12u) {
                        /* Demote cleanly back to Tier-1 so pathological polymorphic sites never thrash */
                        jst->t2State[rfn] = CH_T2_STATE_DECLINED;
                        uint8_t *t1 = jst->t1CodePtr[rfn];
                        if (t1 != NULL && jst->t1OrigWord0[rfn] != 0u) {
                            ch_jit_restore_entry_words(t1, jst->t1OrigWord0[rfn], jst->t1OrigWord32[rfn]);
                            ChAotFn t1Fn = NULL;
                            memcpy(&t1Fn, &t1, sizeof(t1Fn));
                            vm->funcs[rfn].aotFn = t1Fn;
                            if (meta->t2CodePtr != NULL) {
                                ch_jit_patch_entry_jmp(meta->t2CodePtr, t1);
                            }
                        }
                    }
                }
            }
        }
    }
    return st;
}

void chamois_jit_tier2_promote(ChVmState *vm, uint32_t fnId) {
    if (!vm || !vm->jitEnabled || !vm->jitState || fnId >= vm->numFuncs) return;
    if ((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u) return;
    ChJitState *jst = (ChJitState *)vm->jitState;
    if (jst->compileDepth != 0u) return;
    if (!ch_jit_ensure_meta(jst, fnId)) return;
    if (jst->t2State[fnId] != CH_T2_STATE_NONE) return;
    if (!chamois_jit_tier2_compile(vm, fnId)) {
        jst->t2State[fnId] = CH_T2_STATE_DECLINED;
    }
}

/* =========================================================================
 * Section 3: Bytecode -> CFG + Braun Online SSA IR Builder + Multi-Level Inlining
 * ========================================================================= */

static int t2_bc_reads_reg(uint32_t w, uint32_t r) {
    uint32_t op = w & 0xFFu;
    uint32_t a = (w >> 8) & 0xFFu;
    uint32_t b = (w >> 16) & 0xFFu;
    uint32_t c = (w >> 24) & 0xFFu;
    switch (op) {
        case CH_OP_NOP: case CH_OP_LOAD_CONST: case CH_OP_LOAD_INT: case CH_OP_LOAD_IMM:
        case CH_OP_LOAD_STR: case CH_OP_JMP: case CH_OP_NEW_OBJECT: case CH_OP_NEW_ARRAY:
        case CH_OP_NEW_OBJ_BUF: case CH_OP_NEW_ARR_BUF: case CH_OP_NEW_CLOSURE:
        case CH_OP_GET_UPVAL: case CH_OP_GET_GLOBAL: case CH_OP_ENTER_TRY:
        case CH_OP_LEAVE_TRY: case CH_OP_LOAD_THIS: case CH_OP_LOAD_ARGUMENTS:
            return 0;
        case CH_OP_MOVE: case CH_OP_NEG: case CH_OP_NOT: case CH_OP_BIT_NOT:
        case CH_OP_GET_PROP: case CH_OP_GET_LENGTH: case CH_OP_NEW_CELL:
        case CH_OP_LOAD_CELL: case CH_OP_TYPEOF:
            return r == b;
        case CH_OP_ADD: case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: case CH_OP_MOD:
        case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
        case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR:
        case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE:
        case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ:
        case CH_OP_GET_ELEM: case CH_OP_INSTANCEOF: case CH_OP_SUPER_INIT:
            return r == b || r == c;
        case CH_OP_SET_ELEM:
            return r == a || r == b || r == c;
        case CH_OP_SET_PROP: case CH_OP_ARRAY_PUSH: case CH_OP_STORE_CELL: case CH_OP_SET_PROTO:
            return r == a || r == b;
        case CH_OP_SET_CL_UPVAL:
            return r == a || r == c;
        case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: case CH_OP_SET_GLOBAL:
        case CH_OP_RET: case CH_OP_THROW: case CH_OP_INC_REG: case CH_OP_DEC_REG:
        case CH_OP_SWITCH_INT: case CH_OP_SWITCH_STR:
            return r == a;
        case CH_OP_CALL: case CH_OP_CALL_METHOD: case CH_OP_CONSTRUCT:
            return r >= b && r <= b + c;
        case CH_OP_CALL_THIS: case CH_OP_TAIL_CALL:
            return r >= b && r <= b + c + 1u;
        default:
            return 1;
    }
}

static int t2_bc_writes_reg(uint32_t w, uint32_t *outReg) {
    uint32_t op = w & 0xFFu;
    switch (op) {
        case CH_OP_NOP: case CH_OP_JMP: case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE:
        case CH_OP_SET_PROP: case CH_OP_SET_ELEM: case CH_OP_SET_GLOBAL:
        case CH_OP_STORE_CELL: case CH_OP_SET_CL_UPVAL: case CH_OP_ARRAY_PUSH:
        case CH_OP_RET: case CH_OP_THROW: case CH_OP_ENTER_TRY: case CH_OP_LEAVE_TRY:
        case CH_OP_SET_PROTO: case CH_OP_SWITCH_INT: case CH_OP_SWITCH_STR:
            return 0;
        default:
            *outReg = (w >> 8) & 0xFFu;
            return 1;
    }
}

/* Exact backward bytecode liveness (supports up to 64 JS registers via uint64_t bitmask!). */
static int t2_compute_bc_liveness(
    const uint32_t *canon, uint32_t codeLen, uint32_t numRegs,
    uint64_t *liveIn, uint8_t *isTarget
) {
    if (numRegs > T2_MAX_REGS_FN) return 0;
    uint64_t *liveOut = (uint64_t *)calloc(codeLen, sizeof(uint64_t));
    if (!liveOut) return 0;
    memset(liveIn, 0, (size_t)codeLen * sizeof(uint64_t));
    memset(isTarget, 0, codeLen);
    isTarget[0] = 1u;

    /* Identify basic block headers */
    for (uint32_t pc = 0; pc < codeLen; ) {
        uint32_t w = canon[pc];
        uint32_t op = w & 0xFFu;
        uint32_t nw = ch_insn_word_count(w);
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            uint32_t tgt = (uint32_t)((int32_t)pc + 1 + sbx);
            if (tgt >= codeLen) { free(liveOut); return 0; }
            isTarget[tgt] = 1u;
            if (pc + nw < codeLen) isTarget[pc + nw] = 1u;
        } else if (op == CH_OP_SWITCH_INT) {
            uint32_t range = w >> 16;
            uint32_t basePc = pc + nw;
            int32_t defRel = 0; memcpy(&defRel, &canon[pc + 2u], 4);
            uint32_t dt = basePc + (uint32_t)defRel;
            if (dt < codeLen) isTarget[dt] = 1u;
            for (uint32_t si = 0; si < range; si++) {
                int32_t rel = 0; memcpy(&rel, &canon[pc + 3u + si], 4);
                uint32_t tt = basePc + (uint32_t)rel;
                if (tt < codeLen) isTarget[tt] = 1u;
            }
            if (basePc < codeLen) isTarget[basePc] = 1u;
        } else if (op == CH_OP_RET || op == CH_OP_THROW) {
            if (pc + nw < codeLen) isTarget[pc + nw] = 1u;
        }
        pc += nw;
    }

    /* Collect instruction start PCs once so backward liveness walks truly in reverse order */
    uint32_t *pcs = (uint32_t *)malloc((size_t)codeLen * sizeof(uint32_t));
    if (!pcs) { free(liveOut); return 0; }
    uint32_t nPcs = 0;
    for (uint32_t pc = 0; pc < codeLen; ) {
        pcs[nPcs++] = pc;
        pc += ch_insn_word_count(canon[pc]);
    }

    /* Fixed-point backward liveness (reverse instruction walk converges in 2..3 passes!) */
    int changed = 1;
    uint32_t iters = 0;
    while (changed && iters++ < 64u) {
        changed = 0;
        for (int32_t pi = (int32_t)nPcs - 1; pi >= 0; pi--) {
            uint32_t pc = pcs[pi];
            uint32_t w = canon[pc];
            uint32_t op = w & 0xFFu;
            uint32_t nw = ch_insn_word_count(w);
            uint64_t out = 0;
            if (op == CH_OP_RET || op == CH_OP_THROW) {
                out = 0;
            } else if (op == CH_OP_JMP) {
                int32_t sbx = (int32_t)(int16_t)(w >> 16);
                uint32_t tgt = (uint32_t)((int32_t)pc + 1 + sbx);
                out = liveIn[tgt];
            } else if (op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
                int32_t sbx = (int32_t)(int16_t)(w >> 16);
                uint32_t tgt = (uint32_t)((int32_t)pc + 1 + sbx);
                out = liveIn[tgt];
                if (pc + nw < codeLen) out |= liveIn[pc + nw];
            } else if (op == CH_OP_SWITCH_INT) {
                uint32_t range = w >> 16;
                uint32_t basePc = pc + nw;
                int32_t defRel = 0; memcpy(&defRel, &canon[pc + 2u], 4);
                uint32_t dt = basePc + (uint32_t)defRel;
                if (dt < codeLen) out |= liveIn[dt];
                for (uint32_t si = 0; si < range; si++) {
                    int32_t rel = 0; memcpy(&rel, &canon[pc + 3u + si], 4);
                    uint32_t tt = basePc + (uint32_t)rel;
                    if (tt < codeLen) out |= liveIn[tt];
                }
            } else {
                if (pc + nw < codeLen) out = liveIn[pc + nw];
            }
            uint64_t in = out;
            uint32_t wReg = 0;
            if (t2_bc_writes_reg(w, &wReg) && wReg < 64u) {
                in &= ~(UINT64_C(1) << wReg);
            }
            for (uint32_t r = 0; r < numRegs; r++) {
                if (t2_bc_reads_reg(w, r)) in |= (UINT64_C(1) << r);
            }
            if (in != liveIn[pc] || out != liveOut[pc]) {
                liveIn[pc] = in;
                liveOut[pc] = out;
                changed = 1;
            }
        }
    }
    free(pcs);
    free(liveOut);
    return 1;
}

/* Per-frame Braun online SSA construction state (stack-allocated per inlined frame!) */
typedef struct T2FrameBuilder {
    T2Func     *f;
    ChVmState  *vm;
    uint32_t    fnId;
    const ChFuncMeta *fm;
    const uint32_t *canon;
    uint32_t    codeLen;
    uint32_t    numRegs;
    uint64_t   *liveIn;
    uint8_t    *isTarget;
    uint16_t   *pcToBlock;    /* T2_NONE if not a block start */
    uint16_t    frameBlocks[256];
    uint32_t    numFrameBlocks;

    /* Per-block variable definitions for Braun SSA (indexed by T2Block id in [blockBase .. numBlocks)) */
    uint16_t   *varDefs;      /* [T2_MAX_BLOCKS * T2_MAX_REGS_FN] */
    uint16_t    bypassPred[T2_MAX_BLOCKS]; /* maps inline/poly merge block directly back to pre-call parent block */
    uint8_t     sealed[T2_MAX_BLOCKS];
    uint16_t    incPhis[T2_MAX_BLOCKS][16];
    uint8_t     incPhiRegs[T2_MAX_BLOCKS][16];
    uint8_t     numIncPhis[T2_MAX_BLOCKS];

    /* Compile-time SmallValue peek per JS register within current basic block (for devirtualization/inlining) */
    uint8_t     peekValid[T2_MAX_REGS_FN];
    uint32_t    peekSv[T2_MAX_REGS_FN];
    int32_t     regGlobIc[T2_MAX_REGS_FN];

    /* Inline context */
    uint32_t    inlineDepth;
    uint32_t    inlineStack[T2_MAX_INLINE_DEPTH + 1u];
    uint16_t    parentFs;
    uint16_t    callSiteDstReg;
    uint32_t    parentResumePc;
    uint16_t    thisValNode;
    uint16_t    closureNode;
    uint16_t    newTargetNode;
    uint16_t    argc;
    uint8_t     isCtor;
    uint8_t     thisIsObjOrClosure;
    uint16_t    ctorInstNode; /* OBJ32 for inlined constructor */
    uint16_t    retMergeBlock;
    uint16_t    retVals[32];
    uint16_t    retPreds[32];
    uint32_t    numRets;

    uint16_t    constUndef;
    uint16_t    curBlock;
} T2FrameBuilder;

static inline uint16_t *fb_def_slot(T2FrameBuilder *fb, uint16_t bb, uint32_t r) {
    return &fb->varDefs[(size_t)bb * T2_MAX_REGS_FN + r];
}

static uint16_t fb_read_var(T2FrameBuilder *fb, uint16_t bb, uint32_t r);

static uint16_t fb_try_remove_trivial_phi(T2FrameBuilder *fb, uint16_t phiId) {
    T2Func *f = fb->f;
    T2Node *pn = &f->nodes[phiId];
    uint16_t same = T2_NONE;
    for (uint16_t i = 0; i < pn->extraLen; i += 2u) {
        uint16_t op = (uint16_t)f->extraPool[pn->extraOff + i + 1u];
        if (op == same || op == phiId) continue;
        if (same != T2_NONE) return phiId;
        same = op;
    }
    if (same == T2_NONE) same = fb->constUndef;
    return same;
}

static uint16_t fb_add_phi_operands(T2FrameBuilder *fb, uint16_t bb, uint32_t r, uint16_t phiId) {
    T2Func *f = fb->f;
    T2Block *blk = &f->blocks[bb];
    uint16_t np = blk->numPreds;
    uint16_t off = t2_alloc_extra(f, (uint32_t)np * 2u);
    if (f->fail) return phiId;
    f->nodes[phiId].extraOff = off;
    f->nodes[phiId].extraLen = (uint16_t)(np * 2u);
    for (uint16_t i = 0; i < np; i++) {
        uint16_t pred = blk->preds[i];
        uint16_t val = fb_read_var(fb, pred, r);
        f->extraPool[off + i * 2u] = pred;
        f->extraPool[off + i * 2u + 1u] = val;
    }
    return fb_try_remove_trivial_phi(fb, phiId);
}

static uint16_t fb_read_var(T2FrameBuilder *fb, uint16_t bb, uint32_t r) {
    if (fb->f->fail) return fb->constUndef;
    uint16_t *slot = fb_def_slot(fb, bb, r);
    if (*slot != T2_NONE) return *slot;
    if (fb->bypassPred[bb] != T2_NONE) {
        uint16_t val = fb_read_var(fb, fb->bypassPred[bb], r);
        *slot = val;
        return val;
    }
    T2Func *f = fb->f;
    T2Block *blk = &f->blocks[bb];
    uint16_t val;
    if (!fb->sealed[bb]) {
        /* Incomplete PHI (placed at head of bb, operands filled on seal) */
        if (fb->numIncPhis[bb] >= 16u) { f->fail = 1; return fb->constUndef; }
        val = t2_alloc_node(f, T2_PHI, T2_TY_UNKNOWN, 0u, T2_NONE);
        if (f->fail) return fb->constUndef;
        t2_prepend_node(f, bb, val);
        uint8_t idx = fb->numIncPhis[bb]++;
        fb->incPhis[bb][idx] = val;
        fb->incPhiRegs[bb][idx] = (uint8_t)r;
    } else if (blk->numPreds == 0u) {
        val = fb->constUndef;
    } else if (blk->numPreds == 1u) {
        val = fb_read_var(fb, blk->preds[0], r);
    } else {
        val = t2_alloc_node(f, T2_PHI, T2_TY_UNKNOWN, 0u, T2_NONE);
        if (f->fail) return fb->constUndef;
        t2_prepend_node(f, bb, val);
        *slot = val; /* break recursion cycles before reading preds */
        uint16_t res = fb_add_phi_operands(fb, bb, r, val);
        if (res != val) {
            t2_unlink_node(f, val);
            f->nodes[val].flags |= T2F_DEAD;
            val = res;
        }
    }
    *slot = val;
    return val;
}

static inline void fb_write_var(T2FrameBuilder *fb, uint16_t bb, uint32_t r, uint16_t val) {
    if (r < T2_MAX_REGS_FN) *fb_def_slot(fb, bb, r) = val;
}

static void fb_seal_block(T2FrameBuilder *fb, uint16_t bb) {
    if (fb->sealed[bb] || fb->f->fail) return;
    fb->sealed[bb] = 1u;
    for (uint8_t i = 0; i < fb->numIncPhis[bb]; i++) {
        uint16_t phiId = fb->incPhis[bb][i];
        uint32_t r = fb->incPhiRegs[bb][i];
        /* Ignore trivial replacement during bulk sealing; DCE/copy-prop cleans trivial PHIs cleanly */
        (void)fb_add_phi_operands(fb, bb, r, phiId);
    }
    fb->numIncPhis[bb] = 0u;
}

static uint16_t fb_capture_fs(T2FrameBuilder *fb, uint32_t pc) {
    T2Func *f = fb->f;
    if (f->fail || f->numFrameStates >= T2_MAX_FS) { f->fail = 1; return T2_NONE; }
    uint16_t fsId = (uint16_t)f->numFrameStates++;
    T2FrameState *fs = &f->frameStates[fsId];
    memset(fs, 0, sizeof(*fs));
    fs->fnId = fb->fnId;
    fs->pc = pc;
    fs->parentState = fb->parentFs;
    fs->callSiteDstReg = fb->callSiteDstReg;
    fs->parentResumePc = fb->parentResumePc;
    fs->thisValNode = fb->thisValNode;
    fs->closureNode = fb->closureNode;
    fs->newTargetNode = fb->newTargetNode;
    fs->argc = fb->argc;
    fs->isCtor = fb->isCtor;
    fs->liveOff = f->numFsRegs;

    uint64_t mask = (pc < fb->codeLen) ? fb->liveIn[pc] : 0u;
    uint8_t cnt = 0;
    for (uint32_t r = 0; r < fb->numRegs; r++) {
        if (((mask >> r) & 1u) == 0u) continue;
        if (f->numFsRegs >= T2_MAX_FS_REGS) { f->fail = 1; return T2_NONE; }
        uint16_t v = fb_read_var(fb, fb->curBlock, r);
        f->fsRegs[f->numFsRegs].jsReg = (uint8_t)r;
        f->fsRegs[f->numFsRegs].nodeId = v;
        f->numFsRegs++;
        cnt++;
    }
    fs->numLiveRegs = cnt;
    return fsId;
}

/* Type coercion helpers during IR construction */
static uint16_t fb_as_any(T2FrameBuilder *fb, uint16_t v) {
    T2Func *f = fb->f;
    if (f->fail || v == T2_NONE) return v;
    uint8_t ty = f->nodes[v].type;
    if (ty == T2_TY_ANY || ty == T2_TY_UNKNOWN) return v;
    uint16_t op = (ty == T2_TY_F64) ? T2_BOX_F64
                : (ty == T2_TY_I32) ? T2_BOX_I32
                : (ty == T2_TY_BOOL) ? T2_BOX_BOOL
                : T2_BOX_OBJ32;
    uint16_t n = t2_emit(f, fb->curBlock, op, T2_TY_ANY, 0u, T2_NONE);
    f->nodes[n].in[0] = v;
    return n;
}

static uint16_t fb_as_f64(T2FrameBuilder *fb, uint16_t v, uint16_t fs) {
    T2Func *f = fb->f;
    if (f->fail || v == T2_NONE) return v;
    uint8_t ty = f->nodes[v].type;
    if (ty == T2_TY_F64) return v;
    if (ty == T2_TY_I32) {
        uint16_t n = t2_emit(f, fb->curBlock, T2_I32_TO_F64, T2_TY_F64, 0u, T2_NONE);
        f->nodes[n].in[0] = v;
        return n;
    }
    if (ty == T2_TY_ANY || ty == T2_TY_UNKNOWN) {
        uint16_t n = t2_emit(f, fb->curBlock, T2_UNBOX_F64, T2_TY_F64, T2F_DEOPT, fs);
        f->nodes[n].in[0] = v;
        return n;
    }
    /* BOOL or OBJ32 -> box first then unbox (will deopt cleanly if reached) */
    uint16_t boxed = fb_as_any(fb, v);
    uint16_t n = t2_emit(f, fb->curBlock, T2_UNBOX_F64, T2_TY_F64, T2F_DEOPT, fs);
    f->nodes[n].in[0] = boxed;
    return n;
}

static uint16_t fb_as_i32_trunc(T2FrameBuilder *fb, uint16_t v, uint16_t fs) {
    T2Func *f = fb->f;
    if (f->fail || v == T2_NONE) return v;
    uint8_t ty = f->nodes[v].type;
    if (ty == T2_TY_I32) return v;
    if (ty == T2_TY_F64) {
        uint16_t n = t2_emit(f, fb->curBlock, T2_F64_TO_I32, T2_TY_I32, 0u, T2_NONE);
        f->nodes[n].in[0] = v;
        f->nodes[n].imm0 = 1u; /* JS ToInt32 wrapping via fjcvtzs/fcvtzs */
        return n;
    }
    uint16_t d = fb_as_f64(fb, v, fs);
    uint16_t n = t2_emit(f, fb->curBlock, T2_F64_TO_I32, T2_TY_I32, 0u, T2_NONE);
    f->nodes[n].in[0] = d;
    f->nodes[n].imm0 = 1u;
    return n;
}

static uint16_t fb_as_obj32(T2FrameBuilder *fb, uint16_t v, uint16_t fs) {
    T2Func *f = fb->f;
    if (f->fail || v == T2_NONE) return v;
    if (f->nodes[v].type == T2_TY_OBJ32) return v;
    uint16_t a = fb_as_any(fb, v);
    uint16_t n = t2_emit(f, fb->curBlock, T2_GUARD_OBJ, T2_TY_OBJ32, T2F_DEOPT, fs);
    f->nodes[n].in[0] = a;
    return n;
}

static uint16_t fb_as_bool(T2FrameBuilder *fb, uint16_t v) {
    T2Func *f = fb->f;
    if (f->fail || v == T2_NONE) return v;
    if (f->nodes[v].type == T2_TY_BOOL) return v;
    if (f->nodes[v].type == T2_TY_OBJ32) {
        uint16_t c = t2_emit(f, fb->curBlock, T2_CONST_BOOL, T2_TY_BOOL, 0u, T2_NONE);
        f->nodes[c].imm0 = 1u;
        return c;
    }
    uint16_t n = t2_emit(f, fb->curBlock, T2_TO_BOOL, T2_TY_BOOL, 0u, T2_NONE);
    f->nodes[n].in[0] = v;
    return n;
}

static void fb_emit_guard_epoch(T2FrameBuilder *fb, uint16_t fs) {
    uint16_t g = t2_emit(fb->f, fb->curBlock, T2_GUARD_EPOCH, T2_TY_VOID, T2F_DEOPT, fs);
    fb->f->nodes[g].imm0 = fb->f->bakedEpoch;
}

/* Forward declaration for recursive multi-level inlining */
static int t2_build_frame_ir(T2FrameBuilder *fb, const uint16_t *inArgs, uint32_t inArgc);

/* Check if a candidate callee function is eligible to inline into fb */
static int t2_can_inline_fn(const T2FrameBuilder *fb, uint32_t calleeFnId, uint32_t argc) {
    const ChVmState *vm = fb->vm;
    if (fb->inlineDepth >= T2_MAX_INLINE_DEPTH) return 0;
    if (calleeFnId >= vm->numFuncs) return 0;
    const ChFuncMeta *cfm = &vm->funcs[calleeFnId];
    uint32_t maxNodes = (cfm->codeLen <= 24u) ? 1500u : 1000u;
    uint32_t maxBlks  = (cfm->codeLen <= 24u) ? 220u  : 160u;
    if (fb->f->numNodes >= maxNodes || fb->f->numBlocks >= maxBlks) return 0;
    /* Never inline functions explicitly declined for Tier-2 (e.g. Tier-1 int64/double/stencil loops!) */
    const ChJitState *jst = (const ChJitState *)vm->jitState;
    if (jst != NULL && calleeFnId < jst->hotnessCap && jst->t2State[calleeFnId] == CH_T2_STATE_DECLINED) {
        return 0;
    }
    /* No recursive inlining of any active ancestor */
    for (uint32_t d = 0; d <= fb->inlineDepth; d++) {
        if (fb->inlineStack[d] == calleeFnId) return 0;
    }
    if (cfm->pad1 != (uint16_t)vm->padFast) return 0;
    if ((cfm->pad0 & CH_FUNC_FLAG_COLD) != 0u) return 0;
    if (cfm->code == NULL || cfm->codeLen == 0u || cfm->codeLen > T2_MAX_INL_CODE) return 0;
    if (cfm->code == chamois_interp_prep_stub_ptr() || cfm->code == chamois_interp_empty_code_ptr()) return 0;
    if (cfm->numRegs == 0u || cfm->numRegs > 48u) return 0;
    if (cfm->numIcs > 0u && cfm->ics == NULL) return 0;
    if (argc > cfm->numRegs) return 0;
    if ((cfm->code[0] & 0xFFu) == 0xFFu) return 0; /* safety against sentinel */

    /* Quick scan on unfused code: reject opcodes/ICs unsafe or deopt-prone inside inlined frames */
    uint32_t tmp[T2_MAX_INL_CODE];
    chamois_interp_unfuse_copy(cfm->code, tmp, cfm->codeLen);
    if ((tmp[0] & 0xFFu) >= CH_OP_COUNT) return 0; /* CH_XOP_FUSE_ENTRY not yet run */
    for (uint32_t pc = 0; pc < cfm->codeLen; ) {
        uint32_t w = tmp[pc];
        uint32_t op = w & 0xFFu;
        if (op == CH_OP_ENTER_TRY || op == CH_OP_LEAVE_TRY ||
            op == CH_OP_LOAD_ARGUMENTS || op == CH_OP_SWITCH_STR ||
            op == CH_OP_NEW_CLOSURE || op == CH_OP_NEW_OBJ_BUF ||
            op == CH_OP_NEW_ARR_BUF || op == CH_OP_SET_GLOBAL) {
            return 0;
        }
        if ((op == CH_OP_GET_PROP || op == CH_OP_SET_PROP || op == CH_OP_CALL_METHOD) &&
            cfm->ics != NULL && pc + 1u < cfm->codeLen) {
            uint32_t icIdx = tmp[pc + 1u] >> 16;
            if (icIdx < cfm->numIcs) {
                const ChPicEntry *e0 = &cfm->ics[icIdx].entries[0];
                uint32_t ek0 = e0->kindEpoch & 0xFFu;
                if (e0->shapeId == CH_PIC_MEGA_SENTINEL) return 0;
                if (op == CH_OP_CALL_METHOD && ek0 == CH_PIC_STRING_PROTO_INLINE) return 0;
            }
        }
        pc += ch_insn_word_count(w);
    }
    return 1;
}

static int t2_fn_returns_prim_only(const ChFuncMeta *cfm) {
    if (!cfm || !cfm->code || cfm->codeLen == 0u || cfm->codeLen > T2_MAX_INL_CODE) return 0;
    uint32_t tmp[T2_MAX_INL_CODE];
    chamois_interp_unfuse_copy(cfm->code, tmp, cfm->codeLen);
    uint8_t isPrim[T2_MAX_REGS_FN];
    memset(isPrim, 0, sizeof(isPrim));
    for (uint32_t r = cfm->numParams; r < cfm->numRegs && r < T2_MAX_REGS_FN; r++) isPrim[r] = 1u;
    for (uint32_t pc = 0; pc < cfm->codeLen; ) {
        uint32_t w = tmp[pc];
        uint32_t op = w & 0xFFu;
        uint32_t a = (w >> 8) & 0xFFu;
        uint32_t rb = (w >> 16) & 0xFFu;
        if (op == CH_OP_RET) {
            if (a >= T2_MAX_REGS_FN || !isPrim[a]) return 0;
        } else {
            uint32_t wr = 0;
            if (t2_bc_writes_reg(w, &wr) && wr < T2_MAX_REGS_FN) {
                if (op == CH_OP_LOAD_IMM || op == CH_OP_LOAD_INT || op == CH_OP_LOAD_CONST || op == CH_OP_LOAD_STR) {
                    isPrim[wr] = 1u;
                } else if (op == CH_OP_MOVE && rb < T2_MAX_REGS_FN) {
                    isPrim[wr] = isPrim[rb];
                } else {
                    isPrim[wr] = 0u;
                }
            }
        }
        pc += ch_insn_word_count(w);
    }
    return 1;
}

/* Inline calleeFnId into fb->curBlock, returning the merged return value SSA node (or T2_NONE on fail). */
static uint16_t t2_splice_inline_call(
    T2FrameBuilder *parentFb,
    uint32_t calleeFnId,
    uint16_t fsBeforeCall,
    uint32_t callDstReg,
    uint32_t parentResumePc,
    uint16_t thisValNode,
    uint16_t closureNode,
    uint16_t newTargetNode,
    uint8_t  isCtor,
    uint16_t ctorInstNode,
    const uint16_t *argNodes,
    uint32_t argc
) {
    T2Func *f = parentFb->f;
    const ChFuncMeta *cfm = &parentFb->vm->funcs[calleeFnId];
    uint32_t *cCanon = (uint32_t *)malloc((size_t)cfm->codeLen * 4u);
    uint64_t *cLive = (uint64_t *)calloc(cfm->codeLen, sizeof(uint64_t));
    uint8_t  *cTgt = (uint8_t *)calloc(cfm->codeLen, 1u);
    uint16_t *cPcToB = (uint16_t *)malloc((size_t)cfm->codeLen * sizeof(uint16_t));
    T2FrameBuilder *cfb = (T2FrameBuilder *)calloc(1, sizeof(T2FrameBuilder));
    if (!cCanon || !cLive || !cTgt || !cPcToB || !cfb) {
        free(cCanon); free(cLive); free(cTgt); free(cPcToB); free(cfb);
        f->fail = 1;
        return T2_NONE;
    }
    chamois_interp_unfuse_copy(cfm->code, cCanon, cfm->codeLen);
    if (!t2_compute_bc_liveness(cCanon, cfm->codeLen, cfm->numRegs, cLive, cTgt)) {
        free(cCanon); free(cLive); free(cTgt); free(cPcToB); free(cfb);
        return T2_NONE;
    }

    /* Update stack-budget tracking for prologue pre-check */
    uint32_t newDepth = parentFb->inlineDepth + 1u;
    if (newDepth > f->maxInlineDepth) f->maxInlineDepth = newDepth;
    uint32_t regSum = 0;
    for (uint32_t d = 0; d <= parentFb->inlineDepth; d++) {
        regSum += parentFb->vm->funcs[parentFb->inlineStack[d]].numRegs;
    }
    regSum += cfm->numRegs;
    if (regSum > f->maxTotalInlineRegs) f->maxTotalInlineRegs = regSum;

    cfb->f = f;
    cfb->vm = parentFb->vm;
    cfb->fnId = calleeFnId;
    cfb->fm = cfm;
    cfb->canon = cCanon;
    cfb->codeLen = cfm->codeLen;
    cfb->numRegs = cfm->numRegs;
    cfb->liveIn = cLive;
    cfb->isTarget = cTgt;
    cfb->pcToBlock = cPcToB;
    cfb->varDefs = (uint16_t *)malloc((size_t)T2_MAX_BLOCKS * T2_MAX_REGS_FN * sizeof(uint16_t));
    if (!cfb->varDefs) {
        free(cCanon); free(cLive); free(cTgt); free(cPcToB); free(cfb);
        f->fail = 1;
        return T2_NONE;
    }
    memset(cfb->varDefs, 0xFF, (size_t)T2_MAX_BLOCKS * T2_MAX_REGS_FN * sizeof(uint16_t));
    memset(cfb->bypassPred, 0xFF, sizeof(cfb->bypassPred));
    cfb->inlineDepth = newDepth;
    memcpy(cfb->inlineStack, parentFb->inlineStack, (size_t)(parentFb->inlineDepth + 1u) * sizeof(uint32_t));
    cfb->inlineStack[newDepth] = calleeFnId;
    cfb->parentFs = fsBeforeCall;
    cfb->callSiteDstReg = (uint16_t)callDstReg;
    cfb->parentResumePc = parentResumePc;
    cfb->thisValNode = thisValNode;
    cfb->closureNode = closureNode;
    cfb->newTargetNode = newTargetNode;
    cfb->argc = (uint16_t)argc;
    cfb->isCtor = isCtor & 1u;
    cfb->thisIsObjOrClosure = (isCtor >> 1) & 1u;
    cfb->ctorInstNode = ctorInstNode;
    cfb->constUndef = parentFb->constUndef;
    cfb->retMergeBlock = t2_new_block(f);

    /* Bridge parentFb->curBlock into callee entry block */
    uint16_t savedParentBlk = parentFb->curBlock;
    uint16_t entryBlk = t2_new_block(f);
    uint16_t j = t2_emit(f, savedParentBlk, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
    f->nodes[j].imm0 = entryBlk;
    t2_add_edge(f, savedParentBlk, entryBlk);
    cfb->curBlock = entryBlk;

    int ok = t2_build_frame_ir(cfb, argNodes, argc);
    uint16_t retVal = parentFb->constUndef;
    if (ok && !f->fail) {
        parentFb->curBlock = cfb->retMergeBlock;
        parentFb->bypassPred[cfb->retMergeBlock] = savedParentBlk;
        parentFb->sealed[cfb->retMergeBlock] = 1u;
        if (cfb->numRets == 0u) {
            /* Callee never returned (all paths threw/deopted) */
            retVal = parentFb->constUndef;
        } else if (cfb->numRets == 1u) {
            retVal = cfb->retVals[0];
        } else {
            uint16_t phi = t2_alloc_node(f, T2_PHI, T2_TY_UNKNOWN, 0u, T2_NONE);
            t2_prepend_node(f, cfb->retMergeBlock, phi);
            uint16_t off = t2_alloc_extra(f, cfb->numRets * 2u);
            if (!f->fail) {
                f->nodes[phi].extraOff = off;
                f->nodes[phi].extraLen = (uint16_t)(cfb->numRets * 2u);
                for (uint32_t ri = 0; ri < cfb->numRets; ri++) {
                    f->extraPool[off + ri * 2u] = cfb->retPreds[ri];
                    f->extraPool[off + ri * 2u + 1u] = cfb->retVals[ri];
                }
            }
            retVal = phi;
        }
    }

    free(cfb->varDefs);
    free(cCanon);
    free(cLive);
    free(cTgt);
    free(cPcToB);
    free(cfb);
    return (ok && !f->fail) ? retVal : T2_NONE;
}

/* Resolve a warmed ChPicEntry for a prototype method into (protoOff, oldGenClOff, calleeFnId). */
static int t2_resolve_proto_method_entry(
    const ChVmState *vm, const ChPicEntry *e,
    uint32_t *outProtoOff, uint32_t *outClOff, uint32_t *outFnId
) {
    if (e->shapeId == 0u || e->shapeId == CH_PIC_MEGA_SENTINEL || CH_SHAPE_IS_DICT(e->shapeId)) return 0;
    if ((e->kindEpoch >> 8) != vm->picEpoch) return 0;
    uint32_t k = e->kindEpoch & 0xFFu;
    const uint8_t *cage = vm->cageBase;
    uint32_t clOff = 0u;
    if (k == CH_PIC_PROTO_METHOD) {
        if (e->aux == 0u || e->aux < vm->nurseryEnd || e->slot == 0u || e->slot < vm->nurseryEnd) return 0;
        clOff = e->slot;
    } else if (k == CH_PIC_PROTO_INLINE || k == CH_PIC_PROTO_DEEP_INLINE || k == CH_PIC_PROTO_OVERFLOW) {
        uint32_t holder = e->aux;
        if (holder == 0u || holder < vm->nurseryEnd) return 0;
        uint32_t hops = (k == CH_PIC_PROTO_INLINE) ? 0u : (e->slot >> 16);
        uint32_t slot = (k == CH_PIC_PROTO_INLINE) ? e->slot : (e->slot & 0xFFFFu);
        for (uint32_t h = 0; h < hops; h++) {
            ChObjectCell po;
            memcpy(&po, cage + holder, sizeof(po));
            if (po.header.kind != CH_CELL_OBJECT || po.proto == 0u || po.proto < vm->nurseryEnd) return 0;
            holder = po.proto;
        }
        ChObjectCell ho;
        memcpy(&ho, cage + holder, sizeof(ho));
        if (ho.header.kind != CH_CELL_OBJECT || (ho.header.flags & CH_FLAG_PROTO_HOLDER) == 0u) return 0;
        uint32_t sv = CH_SV_EMPTY;
        if (k == CH_PIC_PROTO_OVERFLOW) {
            if (ho.overflow == 0u || ho.overflow < vm->nurseryEnd) return 0;
            ChSmallValueArrayCell ovf;
            memcpy(&ovf, cage + ho.overflow, sizeof(ovf));
            if (ovf.header.kind != CH_CELL_SV_ARRAY || slot >= ovf.len) return 0;
            memcpy(&sv, cage + ho.overflow + sizeof(ChSmallValueArrayCell) + (size_t)slot * 4u, 4);
        } else {
            if (slot >= ho.header.aux) return 0;
            memcpy(&sv, cage + holder + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        }
        if ((sv & CH_STAG_MASK) != CH_STAG_CLOSURE) return 0;
        clOff = sv & ~7u;
        if (clOff == 0u || clOff < vm->nurseryEnd) return 0;
    } else {
        return 0;
    }
    ChCellHeader ch;
    memcpy(&ch, cage + clOff, sizeof(ch));
    if (ch.kind != CH_CELL_CLOSURE || (ch.flags & CH_FLAG_CLASS_CTOR) != 0u) return 0;
    if ((ch.extra & CH_UNMAT_FN_BIT) != 0u || ch.extra >= vm->numFuncs) return 0;
    *outProtoOff = e->aux;
    *outClOff = clOff;
    *outFnId = ch.extra;
    return 1;
}

/* Resolve `Math.sqrt/abs/floor/ceil/trunc` at a warmed CALL_METHOD site. A store to an existing
 * property of `Math` does not bump picEpoch (Math is not a prototype holder), so the caller must
 * guard the method slot: outEntry gives its shape and slot, outFnOff the old-gen native function. */
static uint32_t t2_peek_math_unary(
    const ChVmState *vm, const ChFuncMeta *fm, uint32_t icIdx, int32_t recvGlobIc,
    uint32_t *outMathOff, uint32_t *outFnOff, ChPicEntry *outEntry
) {
    if (!vm || !vm->cageBase || !fm || !fm->ics || icIdx >= fm->numIcs) return 0u;
    if (recvGlobIc < 0 || (uint32_t)recvGlobIc >= fm->numIcs) return 0u;
    uint32_t recvSv = 0;
    if (!ch_jit_peek_global_sv(vm, &fm->ics[(uint32_t)recvGlobIc], &recvSv)) return 0u;
    if ((recvSv & CH_STAG_MASK) != CH_STAG_OBJECT || recvSv == 0u || recvSv < vm->nurseryEnd) return 0u;
    const uint8_t *cage = vm->cageBase;
    ChObjectCell obj;
    memcpy(&obj, cage + recvSv, sizeof(obj));
    if (obj.header.kind != CH_CELL_OBJECT) return 0u;
    const ChPicEntry e = fm->ics[icIdx].entries[0];
    if (e.shapeId != obj.header.extra || (e.kindEpoch >> 8) != vm->picEpoch) return 0u;
    uint32_t ek = e.kindEpoch & 0xFFu;
    uint32_t fnSv = 0;
    if (ek == CH_PIC_OWN_INLINE) {
        if (e.slot >= obj.header.aux) return 0u;
        memcpy(&fnSv, cage + recvSv + sizeof(ChObjectCell) + (size_t)e.slot * 4u, 4);
    } else if (ek == CH_PIC_OWN_OVERFLOW) {
        if (obj.overflow == 0u) return 0u;
        ChSmallValueArrayCell ovf;
        memcpy(&ovf, cage + obj.overflow, sizeof(ovf));
        if (ovf.header.kind != CH_CELL_SV_ARRAY || e.slot >= ovf.len) return 0u;
        memcpy(&fnSv, cage + obj.overflow + sizeof(ChSmallValueArrayCell) + (size_t)e.slot * 4u, 4);
    } else return 0u;
    if ((fnSv & CH_STAG_MASK) != CH_STAG_OBJECT || fnSv == 0u) return 0u;
    ChCellHeader nh;
    memcpy(&nh, cage + fnSv, sizeof(nh));
    if (nh.kind != CH_CELL_NATIVE_FN || (nh.flags & CH_FLAG_JSI_HOST_FN) != 0u) return 0u;
    if (nh.aux == CH_NATIVE_FAST_MATH_SQRT || nh.aux == CH_NATIVE_FAST_MATH_ABS ||
        nh.aux == CH_NATIVE_FAST_MATH_FLOOR || nh.aux == CH_NATIVE_FAST_MATH_CEIL ||
        nh.aux == CH_NATIVE_FAST_MATH_TRUNC) {
        if (fnSv < vm->nurseryEnd || CH_SHAPE_IS_DICT(e.shapeId)) return 0u;
        *outMathOff = recvSv;
        *outFnOff = fnSv;
        *outEntry = e;
        return (uint32_t)nh.aux;
    }
    return 0u;
}

static inline uint32_t t2_global_atom(const ChFuncMeta *fm, uint32_t localAtom) {
    return (fm->atomMap != NULL && localAtom < fm->atomMapCount) ? fm->atomMap[localAtom] : localAtom;
}

static int t2_build_frame_ir(T2FrameBuilder *fb, const uint16_t *inArgs, uint32_t inArgc) {
    T2Func *f = fb->f;
    ChVmState *vm = fb->vm;
    const ChFuncMeta *fm = fb->fm;
    const uint32_t *canon = fb->canon;
    const uint32_t codeLen = fb->codeLen;

    /* Check if any jump actually targets pc = 0 (e.g. a while-loop at function start).
     * Only split out an unsealed `pc0Blk` when pc = 0 has an incoming jump; otherwise keep
     * `entryBlk` directly as pc = 0 (sealed immediately, zero spurious incomplete PHIs!). */
    int pc0HasJump = 0;
    for (uint32_t pc = 0; pc < codeLen && !pc0HasJump; ) {
        uint32_t w = canon[pc];
        uint32_t op = w & 0xFFu;
        uint32_t nw = ch_insn_word_count(w);
        if (op == CH_OP_JMP || op == CH_OP_JMP_FALSE || op == CH_OP_JMP_TRUE) {
            int32_t sbx = (int32_t)(int16_t)(w >> 16);
            if ((uint32_t)((int32_t)pc + 1 + sbx) == 0u) pc0HasJump = 1;
        } else if (op == CH_OP_SWITCH_INT) {
            uint32_t range = w >> 16;
            uint32_t basePc = pc + nw;
            int32_t defRel = 0; memcpy(&defRel, &canon[pc + 2u], 4);
            if (basePc + (uint32_t)defRel == 0u) pc0HasJump = 1;
            for (uint32_t si = 0; si < range; si++) {
                int32_t rel = 0; memcpy(&rel, &canon[pc + 3u + si], 4);
                if (basePc + (uint32_t)rel == 0u) pc0HasJump = 1;
            }
        }
        pc += nw;
    }

    for (uint32_t pc = 0; pc < codeLen; pc++) fb->pcToBlock[pc] = T2_NONE;
    uint16_t entryBlk = fb->curBlock;
    fb->sealed[entryBlk] = 1u;

    /* Initialize entry block registers: params 0..numParams-1, locals numParams..numRegs-1 = UNDEF */
    if (fb->inlineDepth == 0u) {
        for (uint32_t r = 0; r < fm->numParams && r < fb->numRegs; r++) {
            uint16_t p = t2_emit(f, entryBlk, T2_PARAM, T2_TY_ANY, T2F_PINNED, T2_NONE);
            f->nodes[p].imm0 = r;
            fb_write_var(fb, entryBlk, r, p);
        }
        for (uint32_t r = fm->numParams; r < fb->numRegs; r++) {
            fb_write_var(fb, entryBlk, r, fb->constUndef);
        }
    } else {
        for (uint32_t r = 0; r < fb->numRegs; r++) {
            if (r < inArgc) fb_write_var(fb, entryBlk, r, inArgs[r]);
            else fb_write_var(fb, entryBlk, r, fb->constUndef);
        }
    }

    if (pc0HasJump) {
        uint16_t pc0Blk = t2_new_block(f);
        if (f->fail) return 0;
        fb->pcToBlock[0] = pc0Blk;
        fb->frameBlocks[fb->numFrameBlocks++] = pc0Blk;
        if (f->numFrameStates < T2_MAX_FS - 64u) {
            f->blocks[entryBlk].exitFrameState = fb_capture_fs(fb, 0u);
        }
        uint16_t ej = t2_emit(f, entryBlk, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
        f->nodes[ej].imm0 = pc0Blk;
        t2_add_edge(f, entryBlk, pc0Blk);
        fb->curBlock = pc0Blk;
    } else {
        fb->pcToBlock[0] = entryBlk;
        fb->frameBlocks[fb->numFrameBlocks++] = entryBlk;
    }
    for (uint32_t pc = 1; pc < codeLen; pc++) {
        if (fb->isTarget[pc]) {
            if (fb->numFrameBlocks >= 256u) { f->fail = 1; return 0; }
            uint16_t bb = t2_new_block(f);
            if (f->fail) return 0;
            fb->pcToBlock[pc] = bb;
            fb->frameBlocks[fb->numFrameBlocks++] = bb;
        }
    }

    int blockTerminated = 0;
    for (uint32_t r = 0; r < T2_MAX_REGS_FN; r++) {
        fb->peekValid[r] = 0u;
        fb->regGlobIc[r] = -1;
    }

    uint32_t pc = 0;
    while (pc < codeLen && !f->fail) {
        if (pc > 0u && fb->pcToBlock[pc] != T2_NONE) {
            uint16_t nextBlk = fb->pcToBlock[pc];
            if (!blockTerminated) {
                if (f->numFrameStates < T2_MAX_FS - 64u) {
                    f->blocks[fb->curBlock].exitFrameState = fb_capture_fs(fb, pc);
                }
                uint16_t j = t2_emit(f, fb->curBlock, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                f->nodes[j].imm0 = nextBlk;
                t2_add_edge(f, fb->curBlock, nextBlk);
            }
            fb->curBlock = nextBlk;
            blockTerminated = 0;
            for (uint32_t r = 0; r < T2_MAX_REGS_FN; r++) {
                fb->peekValid[r] = 0u;
                fb->regGlobIc[r] = -1;
            }
        }
        if (blockTerminated) {
            pc += ch_insn_word_count(canon[pc]);
            continue;
        }

        const uint32_t w = canon[pc];
        const uint32_t op = w & 0xFFu;
        const uint32_t a = (w >> 8) & 0xFFu;
        const uint32_t rb = (w >> 16) & 0xFFu;
        const uint32_t rc = (w >> 24) & 0xFFu;
        const uint32_t bx = w >> 16;
        const int32_t sbx = (int32_t)(int16_t)(w >> 16);
        const uint32_t nw = ch_insn_word_count(w);

        /* Clear compile-time peek provenance on register overwrites */
        uint32_t wr = 0;
        if (t2_bc_writes_reg(w, &wr) && wr < T2_MAX_REGS_FN &&
            op != CH_OP_MOVE && op != CH_OP_GET_GLOBAL && op != CH_OP_GET_PROP) {
            fb->peekValid[wr] = 0u;
            fb->regGlobIc[wr] = -1;
        }

        switch (op) {
            case CH_OP_NOP:
                break;

            case CH_OP_LOAD_CONST: {
                double d = fm->consts[bx];
                uint64_t bits = 0; memcpy(&bits, &d, 8);
                uint16_t n = t2_emit(f, fb->curBlock, T2_CONST_F64, T2_TY_F64, 0u, T2_NONE);
                f->nodes[n].imm64 = bits;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_LOAD_INT: {
                double d = (double)sbx;
                uint64_t bits = 0; memcpy(&bits, &d, 8);
                uint16_t n = t2_emit(f, fb->curBlock, T2_CONST_F64, T2_TY_F64, 0u, T2_NONE);
                f->nodes[n].imm64 = bits;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_LOAD_IMM: {
                if (rb == 2u || rb == 3u) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_CONST_BOOL, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].imm0 = (rb == 3u) ? 1u : 0u;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else {
                    uint64_t tag = (rb == 0u) ? CH_ETAG_UNDEFINED
                                 : (rb == 1u) ? CH_ETAG_NULL
                                 : (rb == 4u) ? CH_ETAG_EMPTY : CH_ETAG_UNDEFINED;
                    uint16_t n = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                    f->nodes[n].imm64 = tag;
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_LOAD_STR: {
                if (fm->strPool != NULL && bx < fm->numStrings && fm->strPool[bx] != 0u &&
                    ch_as_ptr(fm->strPool[bx]) >= vm->nurseryEnd) {
                    /* Old-gen interned constant string: never moves on minor GC; major GC bumps picEpoch! */
                    uint16_t fs = fb_capture_fs(fb, pc);
                    fb_emit_guard_epoch(fb, fs);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                    f->nodes[n].imm64 = fm->strPool[bx];
                    fb_write_var(fb, fb->curBlock, a, n);
                } else if (fb->inlineDepth > 0u) {
                    /* Inside an inlined callee, fp->fnId is the root caller; deopt to load cold string cleanly */
                    uint16_t fs = fb_capture_fs(fb, pc);
                    t2_emit(f, fb->curBlock, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                    blockTerminated = 1;
                } else {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_LOAD_STR, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                    f->nodes[n].imm0 = bx;
                    f->nodes[n].imm1 = fb->fnId;
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_MOVE: {
                uint16_t v = fb_read_var(fb, fb->curBlock, rb);
                fb_write_var(fb, fb->curBlock, a, v);
                if (a < T2_MAX_REGS_FN && rb < T2_MAX_REGS_FN) {
                    fb->peekValid[a] = fb->peekValid[rb];
                    fb->peekSv[a] = fb->peekSv[rb];
                    fb->regGlobIc[a] = fb->regGlobIc[rb];
                }
                break;
            }

            case CH_OP_ADD: {
                /* 3-way string concat peephole: ADD t, a, b; LOAD_STR s; ADD dst, t, s */
                if (pc + 2u < codeLen && !fb->isTarget[pc + 1u] && !fb->isTarget[pc + 2u] &&
                    (canon[pc + 1u] & 0xFFu) == CH_OP_LOAD_STR &&
                    (canon[pc + 2u] & 0xFFu) == CH_OP_ADD) {
                    uint32_t wStr = canon[pc + 1u];
                    uint32_t wAdd2 = canon[pc + 2u];
                    uint32_t rS = (wStr >> 8) & 0xFFu;
                    uint32_t sIdx = wStr >> 16;
                    uint32_t dst2 = (wAdd2 >> 8) & 0xFFu;
                    uint32_t b2 = (wAdd2 >> 16) & 0xFFu;
                    uint32_t c2 = (wAdd2 >> 24) & 0xFFu;
                    uint64_t nextLive = (pc + 3u < codeLen) ? fb->liveIn[pc + 3u] : 0u;
                    if (b2 == a && c2 == rS && rS != a && fb->inlineDepth == 0u &&
                        (a == dst2 || ((nextLive >> a) & 1u) == 0u) &&
                        (rS == dst2 || ((nextLive >> rS) & 1u) == 0u)) {
                        uint16_t va = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                        uint16_t vb = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rc));
                        uint16_t vs = t2_emit(f, fb->curBlock, T2_LOAD_STR, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                        f->nodes[vs].imm0 = sIdx;
                        f->nodes[vs].imm1 = fb->fnId;
                        uint16_t cc = t2_emit(f, fb->curBlock, T2_GENERIC_CONCAT3, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[cc].in[0] = va;
                        f->nodes[cc].in[1] = vb;
                        f->nodes[cc].in[2] = vs;
                        fb_write_var(fb, fb->curBlock, dst2, cc);
                        pc += 3u;
                        continue;
                    }
                }
                uint16_t vl = fb_read_var(fb, fb->curBlock, rb);
                uint16_t vr = fb_read_var(fb, fb->curBlock, rc);
                uint8_t tl = f->nodes[vl].type, tr = f->nodes[vr].type;
                /* If either input is obviously a string constant, use T2_GENERIC_ADD so we never deopt */
                int isStrConst = (f->nodes[vl].op == T2_LOAD_STR || f->nodes[vr].op == T2_LOAD_STR ||
                                  (f->nodes[vl].op == T2_CONST_ANY && ch_is_string(f->nodes[vl].imm64)) ||
                                  (f->nodes[vr].op == T2_CONST_ANY && ch_is_string(f->nodes[vr].imm64)));
                if (isStrConst) {
                    uint16_t al = fb_as_any(fb, vl);
                    uint16_t ar = fb_as_any(fb, vr);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_GENERIC_ADD, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                    f->nodes[n].in[0] = al;
                    f->nodes[n].in[1] = ar;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else if ((tl == T2_TY_F64 || tl == T2_TY_I32 || tr == T2_TY_F64 || tr == T2_TY_I32)) {
                    uint16_t fs = fb_capture_fs(fb, pc);
                    uint16_t dl = fb_as_f64(fb, vl, fs);
                    uint16_t dr = fb_as_f64(fb, vr, fs);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_FADD, T2_TY_F64, 0u, T2_NONE);
                    f->nodes[n].in[0] = dl;
                    f->nodes[n].in[1] = dr;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else {
                    /* Both generic ANY: use T2_GENERIC_ADD (inline numeric fast path + string cold path, zero deopt!) */
                    uint16_t al = fb_as_any(fb, vl);
                    uint16_t ar = fb_as_any(fb, vr);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_GENERIC_ADD, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                    f->nodes[n].in[0] = al;
                    f->nodes[n].in[1] = ar;
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_SUB: case CH_OP_MUL: case CH_OP_DIV: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t dl = fb_as_f64(fb, fb_read_var(fb, fb->curBlock, rb), fs);
                uint16_t dr = fb_as_f64(fb, fb_read_var(fb, fb->curBlock, rc), fs);
                uint16_t top = (op == CH_OP_SUB) ? T2_FSUB : (op == CH_OP_MUL) ? T2_FMUL : T2_FDIV;
                uint16_t n = t2_emit(f, fb->curBlock, top, T2_TY_F64, 0u, T2_NONE);
                f->nodes[n].in[0] = dl;
                f->nodes[n].in[1] = dr;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_MOD: {
                uint16_t al = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t ar = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rc));
                uint16_t n = t2_emit(f, fb->curBlock, T2_GENERIC_BINOP, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = al;
                f->nodes[n].in[1] = ar;
                f->nodes[n].imm0 = CH_OP_MOD;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NEG: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t d = fb_as_f64(fb, fb_read_var(fb, fb->curBlock, rb), fs);
                uint16_t n = t2_emit(f, fb->curBlock, T2_FNEG, T2_TY_F64, 0u, T2_NONE);
                f->nodes[n].in[0] = d;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_INC_REG: case CH_OP_DEC_REG: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t d = fb_as_f64(fb, fb_read_var(fb, fb->curBlock, a), fs);
                uint16_t one = t2_emit(f, fb->curBlock, T2_CONST_F64, T2_TY_F64, 0u, T2_NONE);
                double od = 1.0; memcpy(&f->nodes[one].imm64, &od, 8);
                uint16_t n = t2_emit(f, fb->curBlock, (op == CH_OP_INC_REG) ? T2_FADD : T2_FSUB, T2_TY_F64, 0u, T2_NONE);
                f->nodes[n].in[0] = d;
                f->nodes[n].in[1] = one;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NOT: {
                uint16_t bv = fb_as_bool(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_NOT_BOOL, T2_TY_BOOL, 0u, T2_NONE);
                f->nodes[n].in[0] = bv;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_BIT_AND: case CH_OP_BIT_OR: case CH_OP_BIT_XOR:
            case CH_OP_SHL: case CH_OP_SHR: case CH_OP_USHR: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t il = fb_as_i32_trunc(fb, fb_read_var(fb, fb->curBlock, rb), fs);
                uint16_t ir = fb_as_i32_trunc(fb, fb_read_var(fb, fb->curBlock, rc), fs);
                uint16_t bop = (op == CH_OP_BIT_AND) ? T2_BIT_AND
                             : (op == CH_OP_BIT_OR)  ? T2_BIT_OR
                             : (op == CH_OP_BIT_XOR) ? T2_BIT_XOR
                             : (op == CH_OP_SHL)     ? T2_SHL
                             : (op == CH_OP_SHR)     ? T2_SHR : T2_USHR;
                uint16_t n = t2_emit(f, fb->curBlock, bop, T2_TY_I32, 0u, T2_NONE);
                f->nodes[n].in[0] = il;
                f->nodes[n].in[1] = ir;
                if (op == CH_OP_USHR) {
                    /* JS >>> yields uint32 (up to 4294967295); widen to F64 immediately so signed I32 never misinterprets bit 31 */
                    uint16_t uf = t2_emit(f, fb->curBlock, T2_U32_TO_F64, T2_TY_F64, 0u, T2_NONE);
                    f->nodes[uf].in[0] = n;
                    fb_write_var(fb, fb->curBlock, a, uf);
                } else {
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_BIT_NOT: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t iv = fb_as_i32_trunc(fb, fb_read_var(fb, fb->curBlock, rb), fs);
                uint16_t n = t2_emit(f, fb->curBlock, T2_BIT_NOT, T2_TY_I32, 0u, T2_NONE);
                f->nodes[n].in[0] = iv;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_LT: case CH_OP_LE: case CH_OP_GT: case CH_OP_GE: {
                uint16_t vl = fb_read_var(fb, fb->curBlock, rb);
                uint16_t vr = fb_read_var(fb, fb->curBlock, rc);
                if (f->nodes[vl].type == T2_TY_I32 && f->nodes[vr].type == T2_TY_I32) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_ICMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = vl; f->nodes[n].in[1] = vr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else {
                    uint16_t fs = fb_capture_fs(fb, pc);
                    uint16_t dl = fb_as_f64(fb, vl, fs);
                    uint16_t dr = fb_as_f64(fb, vr, fs);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_FCMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = dl; f->nodes[n].in[1] = dr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_EQ: case CH_OP_NEQ: case CH_OP_STRICT_EQ: case CH_OP_STRICT_NEQ: {
                uint16_t vl = fb_read_var(fb, fb->curBlock, rb);
                uint16_t vr = fb_read_var(fb, fb->curBlock, rc);
                uint8_t tl = f->nodes[vl].type, tr = f->nodes[vr].type;
                int lNullish = (f->nodes[vl].op == T2_CONST_ANY &&
                                (f->nodes[vl].imm64 == CH_ETAG_NULL || f->nodes[vl].imm64 == CH_ETAG_UNDEFINED));
                int rNullish = (f->nodes[vr].op == T2_CONST_ANY &&
                                (f->nodes[vr].imm64 == CH_ETAG_NULL || f->nodes[vr].imm64 == CH_ETAG_UNDEFINED));
                if ((op == CH_OP_EQ || op == CH_OP_NEQ) && (lNullish || rNullish)) {
                    uint16_t other = lNullish ? vr : vl;
                    if (f->nodes[other].type == T2_TY_OBJ32) {
                        uint16_t c = t2_emit(f, fb->curBlock, T2_CONST_BOOL, T2_TY_BOOL, 0u, T2_NONE);
                        f->nodes[c].imm0 = (op == CH_OP_NEQ) ? 1u : 0u;
                        fb_write_var(fb, fb->curBlock, a, c);
                    } else {
                        uint16_t ao = fb_as_any(fb, other);
                        uint16_t n = t2_emit(f, fb->curBlock, T2_IS_NULLISH, T2_TY_BOOL, 0u, T2_NONE);
                        f->nodes[n].in[0] = ao;
                        f->nodes[n].imm0 = (op == CH_OP_NEQ) ? 1u : 0u;
                        fb_write_var(fb, fb->curBlock, a, n);
                    }
                } else if (tl == T2_TY_I32 && tr == T2_TY_I32) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_ICMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = vl; f->nodes[n].in[1] = vr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else if (tl == T2_TY_OBJ32 && tr == T2_TY_OBJ32) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_OCMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = vl; f->nodes[n].in[1] = vr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else if (tl == T2_TY_BOOL && tr == T2_TY_BOOL) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_ICMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = vl; f->nodes[n].in[1] = vr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else if ((tl == T2_TY_F64 || tl == T2_TY_I32) && (tr == T2_TY_F64 || tr == T2_TY_I32)) {
                    uint16_t fs = fb_capture_fs(fb, pc);
                    uint16_t dl = fb_as_f64(fb, vl, fs);
                    uint16_t dr = fb_as_f64(fb, vr, fs);
                    uint16_t n = t2_emit(f, fb->curBlock, T2_FCMP, T2_TY_BOOL, 0u, T2_NONE);
                    f->nodes[n].in[0] = dl; f->nodes[n].in[1] = dr; f->nodes[n].imm0 = op;
                    fb_write_var(fb, fb->curBlock, a, n);
                } else {
                    /* Speculate F64 compare on == / != when one side is known numeric (typed or peeked
                     * numeric global like STATE_RUNNING / KIND_WORK) and function has not deopt-recompiled yet! */
                    const ChJitState *jst = (const ChJitState *)vm->jitState;
                    int canSpecNum = (jst != NULL && f->rootFnId < jst->hotnessCap && jst->t2RecompCount[f->rootFnId] == 0u);
                    int lNum = (tl == T2_TY_F64 || tl == T2_TY_I32 ||
                                (rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                                 ((fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_SMI ||
                                  (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE)));
                    int rNum = (tr == T2_TY_F64 || tr == T2_TY_I32 ||
                                (rc < T2_MAX_REGS_FN && fb->peekValid[rc] &&
                                 ((fb->peekSv[rc] & CH_STAG_MASK) == CH_STAG_SMI ||
                                  (fb->peekSv[rc] & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE)));
                    int lKnownNonNum = (tl == T2_TY_OBJ32 || tl == T2_TY_BOOL ||
                                        (f->nodes[vl].op == T2_CONST_ANY && f->nodes[vl].imm64 >= CH_FIRST_TAG_BITS));
                    int rKnownNonNum = (tr == T2_TY_OBJ32 || tr == T2_TY_BOOL ||
                                        (f->nodes[vr].op == T2_CONST_ANY && f->nodes[vr].imm64 >= CH_FIRST_TAG_BITS));
                    if (canSpecNum && (lNum || rNum) && !lKnownNonNum && !rKnownNonNum) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint16_t dl = fb_as_f64(fb, vl, fs);
                        uint16_t dr = fb_as_f64(fb, vr, fs);
                        uint16_t n = t2_emit(f, fb->curBlock, T2_FCMP, T2_TY_BOOL, 0u, T2_NONE);
                        f->nodes[n].in[0] = dl; f->nodes[n].in[1] = dr; f->nodes[n].imm0 = op;
                        fb_write_var(fb, fb->curBlock, a, n);
                    } else if (op == CH_OP_STRICT_EQ || op == CH_OP_STRICT_NEQ) {
                        uint16_t al = fb_as_any(fb, vl);
                        uint16_t ar = fb_as_any(fb, vr);
                        uint16_t n = t2_emit(f, fb->curBlock, T2_ANY_STRICT_EQ, T2_TY_BOOL, T2F_SAFEPOINT, T2_NONE);
                        f->nodes[n].in[0] = al;
                        f->nodes[n].in[1] = ar;
                        f->nodes[n].imm0 = (op == CH_OP_STRICT_NEQ) ? 1u : 0u;
                        fb_write_var(fb, fb->curBlock, a, n);
                    } else {
                        uint16_t al = fb_as_any(fb, vl);
                        uint16_t ar = fb_as_any(fb, vr);
                        uint16_t n = t2_emit(f, fb->curBlock, T2_GENERIC_CMP, T2_TY_BOOL, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[n].in[0] = al;
                        f->nodes[n].in[1] = ar;
                        f->nodes[n].imm0 = op;
                        fb_write_var(fb, fb->curBlock, a, n);
                    }
                }
                break;
            }

            case CH_OP_JMP: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                uint16_t tgtBlk = fb->pcToBlock[targetPc];
                if (sbx < 0) {
                    uint16_t fs = fb_capture_fs(fb, targetPc);
                    t2_emit(f, fb->curBlock, T2_LOOP_CHECK, T2_TY_VOID, T2F_PINNED | T2F_DEOPT, fs);
                }
                f->blocks[fb->curBlock].exitFrameState = fb_capture_fs(fb, targetPc);
                uint16_t j = t2_emit(f, fb->curBlock, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                f->nodes[j].imm0 = tgtBlk;
                t2_add_edge(f, fb->curBlock, tgtBlk);
                blockTerminated = 1;
                break;
            }

            case CH_OP_JMP_FALSE: case CH_OP_JMP_TRUE: {
                uint32_t targetPc = (uint32_t)((int32_t)pc + 1 + sbx);
                uint16_t tgtBlk = fb->pcToBlock[targetPc];
                uint16_t fallBlk = (pc + 1u < codeLen) ? fb->pcToBlock[pc + 1u] : T2_NONE;
                if (fallBlk == T2_NONE) { f->fail = 1; break; }
                uint16_t cond = fb_as_bool(fb, fb_read_var(fb, fb->curBlock, a));
                if (sbx < 0) {
                    uint16_t backBlk = t2_new_block(f);
                    uint16_t br = t2_emit(f, fb->curBlock, T2_BRANCH, T2_TY_VOID, 0u, T2_NONE);
                    f->nodes[br].in[0] = cond;
                    f->nodes[br].imm0 = (op == CH_OP_JMP_TRUE) ? backBlk : fallBlk;
                    f->nodes[br].imm1 = (op == CH_OP_JMP_TRUE) ? fallBlk : backBlk;
                    t2_add_edge(f, fb->curBlock, backBlk);
                    t2_add_edge(f, fb->curBlock, fallBlk);
                    fb->curBlock = backBlk;
                    fb->sealed[backBlk] = 1u;
                    uint16_t fs = fb_capture_fs(fb, targetPc);
                    t2_emit(f, backBlk, T2_LOOP_CHECK, T2_TY_VOID, T2F_PINNED | T2F_DEOPT, fs);
                    uint16_t j = t2_emit(f, backBlk, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                    f->nodes[j].imm0 = tgtBlk;
                    t2_add_edge(f, backBlk, tgtBlk);
                } else {
                    uint16_t br = t2_emit(f, fb->curBlock, T2_BRANCH, T2_TY_VOID, 0u, T2_NONE);
                    f->nodes[br].in[0] = cond;
                    f->nodes[br].imm0 = (op == CH_OP_JMP_TRUE) ? tgtBlk : fallBlk;
                    f->nodes[br].imm1 = (op == CH_OP_JMP_TRUE) ? fallBlk : tgtBlk;
                    t2_add_edge(f, fb->curBlock, tgtBlk);
                    t2_add_edge(f, fb->curBlock, fallBlk);
                }
                blockTerminated = 1;
                break;
            }

            case CH_OP_SWITCH_INT: {
                uint32_t range = bx;
                uint32_t basePc = pc + nw;
                int32_t minVal = 0, defRel = 0;
                memcpy(&minVal, &canon[pc + 1u], 4);
                memcpy(&defRel, &canon[pc + 2u], 4);
                if (range > 28u) { f->fail = 1; break; }
                uint16_t discAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_INT, T2_TY_VOID, 0u, T2_NONE);
                f->nodes[sw].in[0] = discAny;
                f->nodes[sw].imm0 = (uint32_t)minVal;
                f->nodes[sw].imm1 = range;
                uint16_t off = t2_alloc_extra(f, range + 1u);
                if (!f->fail) {
                    f->nodes[sw].extraOff = off;
                    f->nodes[sw].extraLen = (uint16_t)(range + 1u);
                    for (uint32_t si = 0; si < range; si++) {
                        int32_t rel = 0; memcpy(&rel, &canon[pc + 3u + si], 4);
                        uint16_t tb = fb->pcToBlock[basePc + (uint32_t)rel];
                        f->extraPool[off + si] = tb;
                        t2_add_edge(f, fb->curBlock, tb);
                    }
                    uint16_t db = fb->pcToBlock[basePc + (uint32_t)defRel];
                    f->extraPool[off + range] = db;
                    t2_add_edge(f, fb->curBlock, db);
                }
                blockTerminated = 1;
                break;
            }

            case CH_OP_NEW_OBJECT: {
                uint32_t cap = (rb >= 4u) ? rb : 4u;
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_OBJ, T2_TY_OBJ32, T2F_SAFEPOINT | T2F_FRESH_OBJ, T2_NONE);
                f->nodes[n].in[0] = T2_NONE; /* vm->objectProto */
                f->nodes[n].imm0 = cap;
                f->nodes[n].imm1 = 0u; /* shape 0 */
                f->nodes[n].imm64 = 0u;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NEW_ARRAY: {
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_ARRAY, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].imm0 = rb;
                f->nodes[n].imm1 = rc;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NEW_OBJ_BUF: {
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_OBJ_BUF, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].imm0 = bx;
                f->nodes[n].imm1 = fb->fnId;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NEW_ARR_BUF: {
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_ARR_BUF, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].imm0 = bx;
                f->nodes[n].imm1 = fb->fnId;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_GET_PROP: {
                uint32_t ext = canon[pc + 1u];
                uint32_t icIdx = ext >> 16;
                uint32_t localAtom = ext & 0xFFFFu;
                uint32_t gAtom = t2_global_atom(fm, localAtom);
                uint16_t objV = fb_read_var(fb, fb->curBlock, rb);

                /* Update compile-time peek provenance for static/prototype chains */
                if (a < T2_MAX_REGS_FN) {
                    fb->regGlobIc[a] = -1;
                    uint32_t psv = 0;
                    if (rb < T2_MAX_REGS_FN && fb->peekValid[rb] && fm->ics != NULL && icIdx < fm->numIcs &&
                        ch_jit_peek_prop_sv(vm, fb->peekSv[rb], &fm->ics[icIdx], &psv)) {
                        fb->peekValid[a] = 1u;
                        fb->peekSv[a] = psv;
                    } else {
                        fb->peekValid[a] = 0u;
                    }
                }

                int specialized = 0;
                if (fm->ics != NULL && icIdx < fm->numIcs) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    /* Collect warmed own-inline and epoch-valid proto-inline/proto-absent entries */
                    uint32_t cKind[4], cShape[4], cSlot[4], cProto[4];
                    uint32_t nOwn = 0, nMix = 0, nAll = 0;
                    int allOwnSameSlot = 1, hasMega = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        ChPicEntry e = pic->entries[k];
                        if (e.shapeId == CH_PIC_MEGA_SENTINEL) { hasMega = 1; break; }
                        if (e.shapeId == 0u) break;
                        uint32_t ek = e.kindEpoch & 0xFFu;
                        if (ek == CH_PIC_EMPTY) break;
                        nAll++;
                        if (ek == CH_PIC_OWN_INLINE && !CH_SHAPE_IS_DICT(e.shapeId)) {
                            if (nOwn > 0u && e.slot != cSlot[0]) allOwnSameSlot = 0;
                            cKind[nMix] = ek;
                            cShape[nMix] = e.shapeId;
                            cSlot[nMix] = e.slot;
                            cProto[nMix] = 0u;
                            nMix++;
                            nOwn++;
                        } else if ((ek == CH_PIC_PROTO_INLINE || ek == CH_PIC_PROTO_ABSENT) &&
                                   (e.kindEpoch >> 8) == vm->picEpoch &&
                                   !CH_SHAPE_IS_DICT(e.shapeId) && e.aux >= vm->nurseryEnd) {
                            cKind[nMix] = ek;
                            cShape[nMix] = e.shapeId;
                            cSlot[nMix] = e.slot;
                            cProto[nMix] = e.aux;
                            nMix++;
                        }
                    }
                    if (!hasMega && nOwn > 0u && nOwn == nAll) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint16_t o32 = fb_as_obj32(fb, objV, fs);
                        if (nOwn == 1u) {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32;
                            f->nodes[gs].imm0 = cShape[0];
                            uint16_t ld = t2_emit(f, fb->curBlock, T2_LOAD_SLOT, T2_TY_ANY, 0u, fs);
                            f->nodes[ld].in[0] = o32;
                            f->nodes[ld].imm0 = cSlot[0];
                            f->nodes[ld].imm1 = gAtom;
                            fb_write_var(fb, fb->curBlock, a, ld);
                            specialized = 1;
                        } else if (allOwnSameSlot) {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE_SET, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32;
                            f->nodes[gs].imm0 = cShape[0];
                            f->nodes[gs].imm1 = cShape[1];
                            uint32_t s2 = (nOwn > 2u) ? cShape[2] : 0u;
                            uint32_t s3 = (nOwn > 3u) ? cShape[3] : 0u;
                            f->nodes[gs].imm64 = ((uint64_t)s3 << 32) | (uint64_t)s2;
                            uint16_t ld = t2_emit(f, fb->curBlock, T2_LOAD_SLOT, T2_TY_ANY, 0u, fs);
                            f->nodes[ld].in[0] = o32;
                            f->nodes[ld].imm0 = cSlot[0];
                            f->nodes[ld].imm1 = gAtom;
                            fb_write_var(fb, fb->curBlock, a, ld);
                            specialized = 1;
                        } else {
                            /* Polymorphic 2..4 own-inline shapes with different slots: T2_SWITCH_SHAPE */
                            uint16_t defBlk = t2_new_block(f);
                            uint16_t mergeBlk = t2_new_block(f);
                            uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_SHAPE, T2_TY_VOID, 0u, T2_NONE);
                            uint16_t caseOff = t2_alloc_extra(f, nOwn * 3u);
                            uint16_t phi = t2_alloc_node(f, T2_PHI, T2_TY_ANY, 0u, T2_NONE);
                            t2_prepend_node(f, mergeBlk, phi);
                            uint16_t phiOff = t2_alloc_extra(f, nOwn * 2u);
                            if (!f->fail) {
                                f->nodes[sw].in[0] = o32;
                                f->nodes[sw].imm0 = defBlk;
                                f->nodes[sw].imm1 = nOwn;
                                f->nodes[sw].extraOff = caseOff;
                                f->nodes[sw].extraLen = (uint16_t)(nOwn * 3u);
                                f->nodes[phi].extraOff = phiOff;
                                f->nodes[phi].extraLen = (uint16_t)(nOwn * 2u);
                                uint16_t srcBlk = fb->curBlock;
                                t2_add_edge(f, srcBlk, defBlk);
                                fb->sealed[defBlk] = 1u;
                                t2_emit(f, defBlk, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                                for (uint32_t k = 0; k < nOwn; k++) {
                                    uint16_t cb = t2_new_block(f);
                                    f->extraPool[caseOff + k * 3u] = cShape[k];
                                    f->extraPool[caseOff + k * 3u + 1u] = 0u;
                                    f->extraPool[caseOff + k * 3u + 2u] = cb;
                                    t2_add_edge(f, srcBlk, cb);
                                    fb->sealed[cb] = 1u;
                                    uint16_t ld = t2_emit(f, cb, T2_LOAD_SLOT, T2_TY_ANY, 0u, fs);
                                    f->nodes[ld].in[0] = o32;
                                    f->nodes[ld].imm0 = cSlot[k];
                                    f->nodes[ld].imm1 = gAtom;
                                    uint16_t jj = t2_emit(f, cb, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                                    f->nodes[jj].imm0 = mergeBlk;
                                    t2_add_edge(f, cb, mergeBlk);
                                    f->extraPool[phiOff + k * 2u] = cb;
                                    f->extraPool[phiOff + k * 2u + 1u] = ld;
                                }
                                fb->sealed[mergeBlk] = 1u;
                                fb->bypassPred[mergeBlk] = srcBlk;
                                fb->curBlock = mergeBlk;
                                fb_write_var(fb, mergeBlk, a, phi);
                                specialized = 1;
                            }
                        }
                    } else if (!hasMega && nMix >= 2u && nMix == nAll) {
                        /* Polymorphic mixed own-inline + proto-inline / proto-absent PIC */
                        uint16_t fs = fb_capture_fs(fb, pc);
                        fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, objV, fs);
                        uint16_t defBlk = t2_new_block(f);
                        uint16_t mergeBlk = t2_new_block(f);
                        uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_SHAPE, T2_TY_VOID, 0u, T2_NONE);
                        uint16_t caseOff = t2_alloc_extra(f, nMix * 3u);
                        uint16_t phi = t2_alloc_node(f, T2_PHI, T2_TY_ANY, 0u, T2_NONE);
                        t2_prepend_node(f, mergeBlk, phi);
                        uint16_t phiOff = t2_alloc_extra(f, nMix * 2u);
                        if (!f->fail) {
                            f->nodes[sw].in[0] = o32;
                            f->nodes[sw].imm0 = defBlk;
                            f->nodes[sw].imm1 = nMix;
                            f->nodes[sw].extraOff = caseOff;
                            f->nodes[sw].extraLen = (uint16_t)(nMix * 3u);
                            f->nodes[phi].extraOff = phiOff;
                            f->nodes[phi].extraLen = (uint16_t)(nMix * 2u);
                            uint16_t srcBlk = fb->curBlock;
                            t2_add_edge(f, srcBlk, defBlk);
                            fb->sealed[defBlk] = 1u;
                            t2_emit(f, defBlk, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                            for (uint32_t k = 0; k < nMix; k++) {
                                uint16_t cb = t2_new_block(f);
                                f->extraPool[caseOff + k * 3u] = cShape[k];
                                f->extraPool[caseOff + k * 3u + 1u] = cProto[k];
                                f->extraPool[caseOff + k * 3u + 2u] = cb;
                                t2_add_edge(f, srcBlk, cb);
                                fb->sealed[cb] = 1u;
                                uint16_t vRes;
                                if (cKind[k] == CH_PIC_OWN_INLINE) {
                                    vRes = t2_emit(f, cb, T2_LOAD_SLOT, T2_TY_ANY, 0u, fs);
                                    f->nodes[vRes].in[0] = o32;
                                    f->nodes[vRes].imm0 = cSlot[k];
                                    f->nodes[vRes].imm1 = gAtom;
                                } else if (cKind[k] == CH_PIC_PROTO_INLINE) {
                                    vRes = t2_emit(f, cb, T2_LOAD_HOLDER_SLOT, T2_TY_ANY, 0u, T2_NONE);
                                    f->nodes[vRes].imm0 = cProto[k];
                                    f->nodes[vRes].imm1 = cSlot[k];
                                } else {
                                    vRes = fb->constUndef;
                                }
                                uint16_t jj = t2_emit(f, cb, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                                f->nodes[jj].imm0 = mergeBlk;
                                t2_add_edge(f, cb, mergeBlk);
                                f->extraPool[phiOff + k * 2u] = cb;
                                f->extraPool[phiOff + k * 2u + 1u] = vRes;
                            }
                            fb->sealed[mergeBlk] = 1u;
                            fb->bypassPred[mergeBlk] = srcBlk;
                            fb->curBlock = mergeBlk;
                            fb_write_var(fb, mergeBlk, a, phi);
                            specialized = 1;
                        }
                    } else if (!hasMega && nAll == 1u) {
                        ChPicEntry e0 = pic->entries[0];
                        uint32_t ek0 = e0.kindEpoch & 0xFFu;
                        if (ek0 == CH_PIC_OWN_OVERFLOW && !CH_SHAPE_IS_DICT(e0.shapeId)) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            uint16_t o32 = fb_as_obj32(fb, objV, fs);
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = e0.shapeId;
                            uint16_t ld = t2_emit(f, fb->curBlock, T2_LOAD_OVF_SLOT, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[ld].in[0] = o32; f->nodes[ld].imm0 = e0.slot; f->nodes[ld].imm1 = gAtom;
                            fb_write_var(fb, fb->curBlock, a, ld);
                            specialized = 1;
                        } else if (ek0 == CH_PIC_PROTO_INLINE && (e0.kindEpoch >> 8) == vm->picEpoch &&
                                   !CH_SHAPE_IS_DICT(e0.shapeId) && e0.aux >= vm->nurseryEnd) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t o32 = fb_as_obj32(fb, objV, fs);
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = e0.shapeId;
                            uint16_t gp = t2_emit(f, fb->curBlock, T2_GUARD_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gp].in[0] = o32; f->nodes[gp].imm0 = e0.aux;
                            uint16_t ld = t2_emit(f, fb->curBlock, T2_LOAD_HOLDER_SLOT, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[ld].imm0 = e0.aux; f->nodes[ld].imm1 = e0.slot;
                            fb_write_var(fb, fb->curBlock, a, ld);
                            specialized = 1;
                        } else if (ek0 == CH_PIC_PROTO_ABSENT && (e0.kindEpoch >> 8) == vm->picEpoch &&
                                   !CH_SHAPE_IS_DICT(e0.shapeId) && e0.aux >= vm->nurseryEnd) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t o32 = fb_as_obj32(fb, objV, fs);
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = e0.shapeId;
                            uint16_t gp = t2_emit(f, fb->curBlock, T2_GUARD_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gp].in[0] = o32; f->nodes[gp].imm0 = e0.aux;
                            fb_write_var(fb, fb->curBlock, a, fb->constUndef);
                            specialized = 1;
                        } else if (ek0 == CH_PIC_CLOSURE_PROTOTYPE && (e0.kindEpoch >> 8) == vm->picEpoch) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t clAny = fb_as_any(fb, objV);
                            uint16_t lp = t2_emit(f, fb->curBlock, T2_LOAD_CLOSURE_PROTO, T2_TY_OBJ32, T2F_DEOPT, fs);
                            f->nodes[lp].in[0] = clAny;
                            fb_write_var(fb, fb->curBlock, a, lp);
                            specialized = 1;
                        } else if (ek0 == CH_PIC_FN_OWN_INLINE && (e0.kindEpoch >> 8) == vm->picEpoch &&
                                   !CH_SHAPE_IS_DICT(e0.shapeId)) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            uint16_t clAny = fb_as_any(fb, objV);
                            uint16_t lf = t2_emit(f, fb->curBlock, T2_LOAD_FN_OWN_SLOT, T2_TY_ANY, T2F_DEOPT, fs);
                            f->nodes[lf].in[0] = clAny;
                            f->nodes[lf].imm0 = e0.slot;
                            f->nodes[lf].imm1 = e0.shapeId;
                            fb_write_var(fb, fb->curBlock, a, lf);
                            specialized = 1;
                        }
                    }
                }
                if (!specialized) {
                    if (fb->inlineDepth > 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        t2_emit(f, fb->curBlock, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                        blockTerminated = 1;
                    } else {
                        uint16_t oAny = fb_as_any(fb, objV);
                        uint16_t gp = t2_emit(f, fb->curBlock, T2_GET_PROP_GENERIC, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[gp].in[0] = oAny;
                        f->nodes[gp].imm0 = localAtom;
                        f->nodes[gp].imm64 = (fm->ics != NULL && icIdx < fm->numIcs) ? (uint64_t)(uintptr_t)&fm->ics[icIdx] : 0u;
                        fb_write_var(fb, fb->curBlock, a, gp);
                    }
                }
                break;
            }

            case CH_OP_SET_PROP: {
                uint32_t ext = canon[pc + 1u];
                uint32_t icIdx = ext >> 16;
                uint32_t rawAtom = (ext & 0xFFFFu) | ((uint32_t)rc << 31);
                uint32_t localAtom = ext & 0xFFFFu;
                uint32_t gAtom = t2_global_atom(fm, localAtom);
                int isDefine = (rc != 0u);
                uint16_t objV = fb_read_var(fb, fb->curBlock, a);
                uint16_t valV = fb_read_var(fb, fb->curBlock, rb);

                int specialized = 0;
                if (fm->ics != NULL && icIdx < fm->numIcs) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    uint32_t cKind[4], cShape[4], cSlot[4], cTargetShape[4], cProto[4];
                    uint32_t nOwn = 0, nValid = 0, nAll = 0;
                    int allOwnSameSlot = 1, hasMega = 0, anyProto = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        ChPicEntry e = pic->entries[k];
                        if (e.shapeId == CH_PIC_MEGA_SENTINEL) { hasMega = 1; break; }
                        if (e.shapeId == 0u && (e.kindEpoch & 0xFFu) == CH_PIC_EMPTY) break;
                        uint32_t ek = e.kindEpoch & 0xFFu;
                        if (ek == CH_PIC_EMPTY) break;
                        nAll++;
                        if (ek == CH_PIC_OWN_INLINE && !CH_SHAPE_IS_DICT(e.shapeId)) {
                            if (nOwn > 0u && e.slot != cSlot[0]) allOwnSameSlot = 0;
                            cKind[nValid] = ek;
                            cShape[nValid] = e.shapeId;
                            cSlot[nValid] = e.slot;
                            cTargetShape[nValid] = 0u;
                            cProto[nValid] = 0u;
                            nValid++;
                            nOwn++;
                        } else if (ek == CH_PIC_ADD_INLINE && !CH_SHAPE_IS_DICT(e.shapeId) &&
                                   !CH_SHAPE_IS_DICT(e.aux) && e.slot < T2_MAX_VOBJ_SLOTS) {
                            cKind[nValid] = ek;
                            cShape[nValid] = e.shapeId;
                            cSlot[nValid] = e.slot;
                            cTargetShape[nValid] = e.aux;
                            cProto[nValid] = 0u;
                            nValid++;
                        } else if (ek == CH_PIC_ADD_INLINE_PROTO && (e.kindEpoch >> 8) == vm->picEpoch &&
                                   !CH_SHAPE_IS_DICT(e.shapeId) &&
                                   !CH_SHAPE_IS_DICT(CH_PIC_ADD_PROTO_SHAPE(e.slot)) &&
                                   CH_PIC_ADD_PROTO_SLOT(e.slot) < T2_MAX_VOBJ_SLOTS) {
                            cKind[nValid] = ek;
                            cShape[nValid] = e.shapeId;
                            cSlot[nValid] = CH_PIC_ADD_PROTO_SLOT(e.slot);
                            cTargetShape[nValid] = CH_PIC_ADD_PROTO_SHAPE(e.slot);
                            cProto[nValid] = e.aux;
                            anyProto = 1;
                            nValid++;
                        }
                    }
                    if (!hasMega && nOwn > 0u && nOwn == nAll && allOwnSameSlot) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint16_t o32 = fb_as_obj32(fb, objV, fs);
                        if (nOwn == 1u) {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = cShape[0];
                        } else {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE_SET, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32;
                            f->nodes[gs].imm0 = cShape[0];
                            f->nodes[gs].imm1 = cShape[1];
                            uint32_t s2 = (nOwn > 2u) ? cShape[2] : 0u;
                            uint32_t s3 = (nOwn > 3u) ? cShape[3] : 0u;
                            f->nodes[gs].imm64 = ((uint64_t)s3 << 32) | (uint64_t)s2;
                        }
                        if (!isDefine) {
                            uint16_t gf = t2_emit(f, fb->curBlock, T2_GUARD_NOT_FROZEN, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gf].in[0] = o32;
                            f->nodes[gf].imm0 = CH_FLAG_FROZEN;
                        }
                        uint16_t st = t2_emit(f, fb->curBlock, T2_STORE_SLOT, T2_TY_VOID, T2F_SIDE_EFF | T2F_SAFEPOINT, T2_NONE);
                        f->nodes[st].in[0] = o32;
                        f->nodes[st].in[1] = valV;
                        f->nodes[st].imm0 = cSlot[0];
                        f->nodes[st].imm64 = gAtom;
                        specialized = 1;
                    } else if (!hasMega && nAll == 1u && nValid == 1u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        if (cKind[0] == CH_PIC_ADD_INLINE_PROTO) fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, objV, fs);
                        uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = cShape[0];
                        if (cKind[0] == CH_PIC_ADD_INLINE_PROTO) {
                            uint16_t gp = t2_emit(f, fb->curBlock, T2_GUARD_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gp].in[0] = o32; f->nodes[gp].imm0 = cProto[0];
                        }
                        uint16_t gf = t2_emit(f, fb->curBlock, T2_GUARD_NOT_FROZEN, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gf].in[0] = o32;
                        f->nodes[gf].imm0 = CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE;
                        uint16_t gc = t2_emit(f, fb->curBlock, T2_GUARD_INLINE_CAP, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gc].in[0] = o32;
                        f->nodes[gc].imm0 = cSlot[0] + 1u;
                        uint16_t st = t2_emit(f, fb->curBlock, T2_STORE_SLOT_ADD, T2_TY_VOID, T2F_SIDE_EFF | T2F_SAFEPOINT, T2_NONE);
                        f->nodes[st].in[0] = o32;
                        f->nodes[st].in[1] = valV;
                        f->nodes[st].imm0 = cSlot[0];
                        f->nodes[st].imm1 = cTargetShape[0];
                        f->nodes[st].imm64 = gAtom;
                        specialized = 1;
                    } else if (!hasMega && nValid >= 2u && nValid == nAll) {
                        /* Polymorphic 2..4-way SET_PROP (mixed OWN_INLINE / ADD_INLINE / ADD_INLINE_PROTO) */
                        uint16_t fs = fb_capture_fs(fb, pc);
                        if (anyProto) fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, objV, fs);
                        uint16_t defBlk = t2_new_block(f);
                        uint16_t mergeBlk = t2_new_block(f);
                        uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_SHAPE, T2_TY_VOID, 0u, T2_NONE);
                        uint16_t caseOff = t2_alloc_extra(f, nValid * 3u);
                        if (!f->fail) {
                            f->nodes[sw].in[0] = o32;
                            f->nodes[sw].imm0 = defBlk;
                            f->nodes[sw].imm1 = nValid;
                            f->nodes[sw].extraOff = caseOff;
                            f->nodes[sw].extraLen = (uint16_t)(nValid * 3u);
                            uint16_t srcBlk = fb->curBlock;
                            t2_add_edge(f, srcBlk, defBlk);
                            fb->sealed[defBlk] = 1u;
                            t2_emit(f, defBlk, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                            for (uint32_t k = 0; k < nValid && !f->fail; k++) {
                                uint16_t cb = t2_new_block(f);
                                f->extraPool[caseOff + k * 3u] = cShape[k];
                                f->extraPool[caseOff + k * 3u + 1u] = cProto[k];
                                f->extraPool[caseOff + k * 3u + 2u] = cb;
                                t2_add_edge(f, srcBlk, cb);
                                fb->sealed[cb] = 1u;
                                if (cKind[k] == CH_PIC_OWN_INLINE) {
                                    if (!isDefine) {
                                        uint16_t gf = t2_emit(f, cb, T2_GUARD_NOT_FROZEN, T2_TY_VOID, T2F_DEOPT, fs);
                                        f->nodes[gf].in[0] = o32;
                                        f->nodes[gf].imm0 = CH_FLAG_FROZEN;
                                    }
                                    uint16_t st = t2_emit(f, cb, T2_STORE_SLOT, T2_TY_VOID, T2F_SIDE_EFF | T2F_SAFEPOINT, T2_NONE);
                                    f->nodes[st].in[0] = o32;
                                    f->nodes[st].in[1] = valV;
                                    f->nodes[st].imm0 = cSlot[k];
                                    f->nodes[st].imm64 = gAtom;
                                } else {
                                    uint16_t gf = t2_emit(f, cb, T2_GUARD_NOT_FROZEN, T2_TY_VOID, T2F_DEOPT, fs);
                                    f->nodes[gf].in[0] = o32;
                                    f->nodes[gf].imm0 = CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE;
                                    uint16_t gc = t2_emit(f, cb, T2_GUARD_INLINE_CAP, T2_TY_VOID, T2F_DEOPT, fs);
                                    f->nodes[gc].in[0] = o32;
                                    f->nodes[gc].imm0 = cSlot[k] + 1u;
                                    uint16_t st = t2_emit(f, cb, T2_STORE_SLOT_ADD, T2_TY_VOID, T2F_SIDE_EFF | T2F_SAFEPOINT, T2_NONE);
                                    f->nodes[st].in[0] = o32;
                                    f->nodes[st].in[1] = valV;
                                    f->nodes[st].imm0 = cSlot[k];
                                    f->nodes[st].imm1 = cTargetShape[k];
                                    f->nodes[st].imm64 = gAtom;
                                }
                                uint16_t jj = t2_emit(f, cb, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                                f->nodes[jj].imm0 = mergeBlk;
                                t2_add_edge(f, cb, mergeBlk);
                            }
                            fb->sealed[mergeBlk] = 1u;
                            fb->bypassPred[mergeBlk] = srcBlk;
                            fb->curBlock = mergeBlk;
                            specialized = 1;
                        }
                    }
                }
                if (!specialized) {
                    if (fb->inlineDepth > 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        t2_emit(f, fb->curBlock, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                        blockTerminated = 1;
                    } else {
                        uint16_t oAny = fb_as_any(fb, objV);
                        uint16_t vAny = fb_as_any(fb, valV);
                        uint16_t sp = t2_emit(f, fb->curBlock, T2_SET_PROP_GENERIC, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[sp].in[0] = oAny;
                        f->nodes[sp].in[1] = vAny;
                        f->nodes[sp].imm0 = rawAtom;
                        f->nodes[sp].imm64 = (fm->ics != NULL && icIdx < fm->numIcs) ? (uint64_t)(uintptr_t)&fm->ics[icIdx] : 0u;
                    }
                }
                break;
            }

            case CH_OP_GET_GLOBAL: {
                uint32_t ext = canon[pc + 1u];
                uint32_t icIdx = ext >> 16;
                uint32_t localAtom = ext & 0xFFFFu;
                if (a < T2_MAX_REGS_FN) {
                    fb->regGlobIc[a] = (int32_t)icIdx;
                    uint32_t gsv = 0;
                    if (fm->ics != NULL && icIdx < fm->numIcs && ch_jit_peek_global_sv(vm, &fm->ics[icIdx], &gsv)) {
                        fb->peekValid[a] = 1u;
                        fb->peekSv[a] = gsv;
                    } else {
                        fb->peekValid[a] = 0u;
                    }
                }
                int specialized = 0;
                if (fm->ics != NULL && icIdx < fm->numIcs) {
                    ChPicEntry e0 = fm->ics[icIdx].entries[0];
                    uint32_t ek0 = e0.kindEpoch & 0xFFu;
                    int epOk = ((e0.kindEpoch >> 8) == vm->picEpoch);
                    if (!epOk && (ek0 == CH_PIC_OWN_INLINE || ek0 == CH_PIC_OWN_OVERFLOW) &&
                        vm->globalObj != 0u && (vm->globalObj & 7u) == 0u) {
                        int lexEmpty = 1;
                        if (vm->globalLexEnv != 0u) {
                            ChCellHeader lh;
                            memcpy(&lh, vm->cageBase + vm->globalLexEnv, sizeof(lh));
                            if (lh.extra != 0u) lexEmpty = 0;
                        }
                        if (lexEmpty) {
                            ChCellHeader gh;
                            memcpy(&gh, vm->cageBase + vm->globalObj, sizeof(gh));
                            if (gh.kind == CH_CELL_OBJECT && gh.extra == e0.shapeId) epOk = 1;
                        }
                    }
                    if (e0.shapeId != 0u && !CH_SHAPE_IS_DICT(e0.shapeId) && epOk &&
                        (ek0 == CH_PIC_OWN_INLINE || ek0 == CH_PIC_OWN_OVERFLOW ||
                         ek0 == CH_PIC_GLOBAL_LEX_INLINE || ek0 == CH_PIC_GLOBAL_LEX_OVERFLOW)) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint32_t flags = (ek0 == CH_PIC_OWN_OVERFLOW || ek0 == CH_PIC_GLOBAL_LEX_OVERFLOW) ? 0x80000000u : 0u;
                        if (ek0 == CH_PIC_GLOBAL_LEX_INLINE || ek0 == CH_PIC_GLOBAL_LEX_OVERFLOW) flags |= 0x40000000u;
                        uint16_t lg = t2_emit(f, fb->curBlock, T2_LOAD_GLOBAL, T2_TY_ANY, T2F_DEOPT, fs);
                        f->nodes[lg].imm0 = (e0.slot & 0x3FFFFFFFu) | flags;
                        f->nodes[lg].imm1 = e0.shapeId;
                        f->nodes[lg].imm64 = t2_global_atom(fm, localAtom);
                        fb_write_var(fb, fb->curBlock, a, lg);
                        specialized = 1;
                    }
                }
                if (!specialized) {
                    if (fb->inlineDepth > 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        t2_emit(f, fb->curBlock, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                        blockTerminated = 1;
                    } else {
                        uint16_t gg = t2_emit(f, fb->curBlock, T2_GET_GLOBAL_GENERIC, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[gg].imm0 = localAtom;
                        f->nodes[gg].imm64 = (fm->ics != NULL && icIdx < fm->numIcs) ? (uint64_t)(uintptr_t)&fm->ics[icIdx] : 0u;
                        fb_write_var(fb, fb->curBlock, a, gg);
                    }
                }
                break;
            }

            case CH_OP_SET_GLOBAL: {
                uint32_t ext = canon[pc + 1u];
                uint32_t icIdx = ext >> 16;
                uint32_t localAtom = ext & 0xFFFFu;
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t sg = t2_emit(f, fb->curBlock, T2_SET_GLOBAL_GENERIC, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[sg].in[0] = vAny;
                f->nodes[sg].imm0 = localAtom;
                f->nodes[sg].imm64 = (fm->ics != NULL && icIdx < fm->numIcs) ? (uint64_t)(uintptr_t)&fm->ics[icIdx] : 0u;
                break;
            }

            case CH_OP_GET_ELEM: {
                uint16_t oAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t kVal = fb_read_var(fb, fb->curBlock, rc);
                uint16_t n = t2_emit(f, fb->curBlock, T2_GET_ELEM, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = oAny;
                f->nodes[n].in[1] = kVal;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_SET_ELEM: {
                uint16_t oAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t kVal = fb_read_var(fb, fb->curBlock, rb);
                uint16_t vVal = fb_read_var(fb, fb->curBlock, rc);
                uint16_t n = t2_emit(f, fb->curBlock, T2_SET_ELEM, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = oAny;
                f->nodes[n].in[1] = kVal;
                f->nodes[n].in[2] = vVal;
                break;
            }

            case CH_OP_GET_LENGTH: {
                uint16_t oAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_GET_LENGTH, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = oAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_ARRAY_PUSH: {
                uint16_t aAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_ARRAY_PUSH, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = aAny;
                f->nodes[n].in[1] = vAny;
                break;
            }

            case CH_OP_GET_UPVAL: {
                uint16_t n = t2_emit(f, fb->curBlock, T2_GET_UPVAL, T2_TY_ANY, 0u, T2_NONE);
                f->nodes[n].in[0] = (fb->inlineDepth == 0u) ? T2_NONE : fb->closureNode;
                f->nodes[n].imm0 = rb;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_NEW_CLOSURE: {
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_CLOSURE, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].imm0 = bx;
                f->nodes[n].imm1 = fb->fnId;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_SET_CL_UPVAL: {
                uint16_t cAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t vVal = fb_read_var(fb, fb->curBlock, rc);
                uint16_t n = t2_emit(f, fb->curBlock, T2_SET_CL_UPVAL, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = cAny;
                f->nodes[n].in[1] = vVal;
                f->nodes[n].imm0 = rb;
                break;
            }

            case CH_OP_NEW_CELL: {
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_NEW_CELL, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].in[0] = vAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_LOAD_CELL: {
                uint16_t fs = fb_capture_fs(fb, pc);
                uint16_t cAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_LOAD_CELL, T2_TY_ANY, T2F_DEOPT, fs);
                f->nodes[n].in[0] = cAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_STORE_CELL: {
                uint16_t cAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_STORE_CELL, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = cAny;
                f->nodes[n].in[1] = vAny;
                f->nodes[n].imm0 = rc;
                break;
            }

            case CH_OP_LOAD_THIS: {
                if (fb->inlineDepth > 0u) {
                    if (rb == 3u) {
                        fb_write_var(fb, fb->curBlock, a, fb->isCtor ? fb->newTargetNode : fb->constUndef);
                    } else if (rb == 2u) {
                        fb_write_var(fb, fb->curBlock, a, fb->closureNode);
                    } else if (rb == 1u) {
                        fb_write_var(fb, fb->curBlock, a, fb->thisValNode);
                    } else {
                        /* Sloppy this inside inlined callee: if already OBJ32 or guarded Closure, use directly! */
                        uint8_t tt = f->nodes[fb->thisValNode].type;
                        if (tt == T2_TY_OBJ32 || fb->thisIsObjOrClosure) {
                            fb_write_var(fb, fb->curBlock, a, fb->thisValNode);
                        } else if (f->nodes[fb->thisValNode].op == T2_CONST_ANY &&
                                   (f->nodes[fb->thisValNode].imm64 == CH_ETAG_UNDEFINED ||
                                    f->nodes[fb->thisValNode].imm64 == CH_ETAG_NULL)) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t g = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[g].imm64 = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;
                            fb_write_var(fb, fb->curBlock, a, g);
                        } else {
                            /* Guard object or deopt */
                            uint16_t fs = fb_capture_fs(fb, pc);
                            uint16_t o = fb_as_obj32(fb, fb->thisValNode, fs);
                            fb_write_var(fb, fb->curBlock, a, o);
                        }
                    }
                } else {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_THIS, T2_TY_ANY, (rb == 0u) ? T2F_SAFEPOINT : 0u, T2_NONE);
                    f->nodes[n].imm0 = rb;
                    fb_write_var(fb, fb->curBlock, a, n);
                }
                break;
            }

            case CH_OP_CALL_METHOD: {
                uint32_t ext = canon[pc + 1u];
                uint32_t icIdx = ext >> 16;
                uint32_t localAtom = ext & 0xFFFFu;
                uint16_t recvV = fb_read_var(fb, fb->curBlock, rb);
                uint16_t argNodes[32];
                uint32_t argc = rc;
                if (argc > 32u) { f->fail = 1; break; }
                for (uint32_t k = 0; k < argc; k++) {
                    argNodes[k] = fb_read_var(fb, fb->curBlock, rb + 1u + k);
                }

                int inlined = 0;
                /* 1. Math unary intrinsics (sqrt/abs/floor/ceil/trunc) */
                if (argc == 1u && rb < T2_MAX_REGS_FN && fb->regGlobIc[rb] >= 0) {
                    uint32_t mathOff = 0u, mathFnOff = 0u;
                    ChPicEntry me;
                    memset(&me, 0, sizeof(me));
                    uint32_t mid = t2_peek_math_unary(vm, fm, icIdx, fb->regGlobIc[rb], &mathOff, &mathFnOff, &me);
                    if (mid != 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        fb_emit_guard_epoch(fb, fs);
                        uint16_t recvAny = fb_as_any(fb, recvV);
                        uint16_t gm = t2_emit(f, fb->curBlock, T2_GUARD_EQ_VAL, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gm].in[0] = recvAny;
                        f->nodes[gm].imm64 = CH_PTAG_OBJECT | (uint64_t)mathOff;
                        /* `Math.sqrt = f` keeps the shape and the epoch, so check the slot value too. */
                        uint16_t mo = fb_as_obj32(fb, recvV, fs);
                        uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gs].in[0] = mo; f->nodes[gs].imm0 = me.shapeId;
                        uint16_t fnLd = t2_emit(f, fb->curBlock,
                                                ((me.kindEpoch & 0xFFu) == CH_PIC_OWN_OVERFLOW) ? T2_LOAD_OVF_SLOT : T2_LOAD_SLOT,
                                                T2_TY_ANY, 0u, T2_NONE);
                        f->nodes[fnLd].in[0] = mo; f->nodes[fnLd].imm0 = me.slot;
                        f->nodes[fnLd].imm1 = t2_global_atom(fm, localAtom);
                        uint16_t gf = t2_emit(f, fb->curBlock, T2_GUARD_EQ_VAL, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gf].in[0] = fnLd;
                        f->nodes[gf].imm64 = CH_PTAG_OBJECT | (uint64_t)mathFnOff;
                        uint16_t d = fb_as_f64(fb, argNodes[0], fs);
                        uint16_t mop = (mid == CH_NATIVE_FAST_MATH_SQRT) ? T2_FSQRT
                                     : (mid == CH_NATIVE_FAST_MATH_ABS)  ? T2_FABS
                                     : (mid == CH_NATIVE_FAST_MATH_FLOOR)? T2_FFLOOR
                                     : (mid == CH_NATIVE_FAST_MATH_CEIL) ? T2_FCEIL : T2_FTRUNC;
                        uint16_t res = t2_emit(f, fb->curBlock, mop, T2_TY_F64, 0u, T2_NONE);
                        f->nodes[res].in[0] = d;
                        fb_write_var(fb, fb->curBlock, a, res);
                        inlined = 1;
                    }
                }

                /* 2. Singleton own-property method (e.g. Vector.prototype.subtract, Strength.stronger) */
                if (!inlined && fm->ics != NULL && icIdx < fm->numIcs &&
                    rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                    (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_OBJECT && fb->peekSv[rb] != 0u) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    ChPicEntry e0 = pic->entries[0];
                    uint32_t ek0 = e0.kindEpoch & 0xFFu;
                    if (ek0 == CH_PIC_OWN_INLINE && !CH_SHAPE_IS_DICT(e0.shapeId) &&
                        pic->entries[1].shapeId == 0u) {
                        uint32_t mSv = 0;
                        if (ch_jit_peek_prop_sv(vm, fb->peekSv[rb], pic, &mSv) &&
                            (mSv & CH_STAG_MASK) == CH_STAG_CLOSURE && (mSv & ~7u) != 0u) {
                            uint32_t mClOff = mSv & ~7u;
                            ChCellHeader mch;
                            memcpy(&mch, vm->cageBase + mClOff, sizeof(mch));
                            if (mch.kind == CH_CELL_CLOSURE && (mch.flags & CH_FLAG_CLASS_CTOR) == 0u &&
                                (mch.extra & CH_UNMAT_FN_BIT) == 0u && t2_can_inline_fn(fb, mch.extra, argc)) {
                                uint16_t fs = fb_capture_fs(fb, pc);
                                uint16_t o32 = fb_as_obj32(fb, recvV, fs);
                                uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = e0.shapeId;
                                uint16_t clLd = t2_emit(f, fb->curBlock, T2_LOAD_SLOT, T2_TY_ANY, 0u, T2_NONE);
                                f->nodes[clLd].in[0] = o32; f->nodes[clLd].imm0 = e0.slot;
                                f->nodes[clLd].imm1 = t2_global_atom(fm, localAtom);
                                uint16_t gcl = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[gcl].in[0] = clLd; f->nodes[gcl].imm0 = mch.extra; f->nodes[gcl].imm1 = 1u;
                                uint16_t res = t2_splice_inline_call(
                                    fb, mch.extra, fs, a, pc + nw, o32, clLd, T2_NONE, 0u, T2_NONE, argNodes, argc
                                );
                                if (res != T2_NONE) {
                                    fb_write_var(fb, fb->curBlock, a, res);
                                    inlined = 1;
                                }
                            }
                        }
                    }
                }

                /* 2b. Static closure own-property method (CH_PIC_FN_OWN_INLINE, e.g. Strength.stronger in DeltaBlue!) */
                if (!inlined && fm->ics != NULL && icIdx < fm->numIcs) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    ChPicEntry e0 = pic->entries[0];
                    uint32_t ek0 = e0.kindEpoch & 0xFFu;
                    if (ek0 == CH_PIC_FN_OWN_INLINE && (e0.kindEpoch >> 8) == vm->picEpoch &&
                        !CH_SHAPE_IS_DICT(e0.shapeId) && pic->entries[1].shapeId == 0u) {
                        uint32_t mSv = 0;
                        int canInlineFnOwn = 0;
                        uint32_t mFnId = UINT32_MAX;
                        if (rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                            (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_CLOSURE && (fb->peekSv[rb] & ~7u) != 0u &&
                            ch_jit_peek_prop_sv(vm, fb->peekSv[rb], pic, &mSv) &&
                            (mSv & CH_STAG_MASK) == CH_STAG_CLOSURE && (mSv & ~7u) != 0u) {
                            ChCellHeader mch;
                            memcpy(&mch, vm->cageBase + (mSv & ~7u), sizeof(mch));
                            if (mch.kind == CH_CELL_CLOSURE && (mch.flags & CH_FLAG_CLASS_CTOR) == 0u &&
                                (mch.extra & CH_UNMAT_FN_BIT) == 0u && mch.extra < vm->numFuncs) {
                                mFnId = mch.extra;
                                if (t2_can_inline_fn(fb, mFnId, argc)) canInlineFnOwn = 1;
                            }
                        }
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint16_t recvAny = fb_as_any(fb, recvV);
                        uint16_t clLd = t2_emit(f, fb->curBlock, T2_LOAD_FN_OWN_SLOT, T2_TY_ANY, T2F_DEOPT, fs);
                        f->nodes[clLd].in[0] = recvAny;
                        f->nodes[clLd].imm0 = e0.slot;
                        f->nodes[clLd].imm1 = e0.shapeId;
                        if (canInlineFnOwn) {
                            uint16_t gcl = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gcl].in[0] = clLd; f->nodes[gcl].imm0 = mFnId; f->nodes[gcl].imm1 = 1u;
                            uint16_t res = t2_splice_inline_call(
                                fb, mFnId, fs, a, pc + nw, recvAny, clLd, T2_NONE, 2u, T2_NONE, argNodes, argc
                            );
                            if (res != T2_NONE) {
                                fb_write_var(fb, fb->curBlock, a, res);
                                inlined = 1;
                            }
                        }
                        if (!inlined && !f->fail) {
                            uint16_t boxedArgs[32];
                            for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                            uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                            f->nodes[cn].in[0] = clLd;
                            f->nodes[cn].in[1] = recvAny;
                            f->nodes[cn].imm0 = argc;
                            f->nodes[cn].imm1 = mFnId;
                            if (argc > 0u) {
                                uint16_t ao = t2_alloc_extra(f, argc);
                                if (!f->fail) {
                                    f->nodes[cn].extraOff = ao;
                                    f->nodes[cn].extraLen = (uint16_t)argc;
                                    for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                                }
                            }
                            fb_write_var(fb, fb->curBlock, a, cn);
                            inlined = 1;
                        }
                    }
                }

                /* 3. Monomorphic & 2..4-way polymorphic prototype methods (Richards / DeltaBlue / RayTrace!) */
                if (!inlined && fm->ics != NULL && icIdx < fm->numIcs) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    uint32_t cShapes[4], cProtos[4], cCls[4], cFns[4];
                    uint32_t nCand = 0, nAll = 0;
                    int hasMega = 0;
                    for (uint32_t k = 0; k < 4u; k++) {
                        ChPicEntry e = pic->entries[k];
                        if (e.shapeId == CH_PIC_MEGA_SENTINEL) { hasMega = 1; break; }
                        if (e.shapeId == 0u || (e.kindEpoch & 0xFFu) == CH_PIC_EMPTY) break;
                        nAll++;
                        uint32_t po = 0, clo = 0, fn = 0;
                        if (t2_resolve_proto_method_entry(vm, &e, &po, &clo, &fn) &&
                            t2_can_inline_fn(fb, fn, argc)) {
                            cShapes[nCand] = e.shapeId;
                            cProtos[nCand] = po;
                            cCls[nCand] = clo;
                            cFns[nCand] = fn;
                            nCand++;
                        }
                    }
                    if (!hasMega && nCand > 0u && nCand == nAll) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, recvV, fs);
                        /* Check if all shapes map to the exact same (proto, cl, fn) */
                        int allSameTarget = 1;
                        for (uint32_t k = 1u; k < nCand; k++) {
                            if (cProtos[k] != cProtos[0] || cFns[k] != cFns[0] || cCls[k] != cCls[0]) {
                                allSameTarget = 0; break;
                            }
                        }
                        if (nCand == 1u || allSameTarget) {
                            if (nCand == 1u) {
                                uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = cShapes[0];
                            } else {
                                uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE_SET, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[gs].in[0] = o32;
                                f->nodes[gs].imm0 = cShapes[0]; f->nodes[gs].imm1 = cShapes[1];
                                uint32_t s2 = (nCand > 2u) ? cShapes[2] : 0u;
                                uint32_t s3 = (nCand > 3u) ? cShapes[3] : 0u;
                                f->nodes[gs].imm64 = ((uint64_t)s3 << 32) | (uint64_t)s2;
                            }
                            uint16_t gp = t2_emit(f, fb->curBlock, T2_GUARD_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gp].in[0] = o32; f->nodes[gp].imm0 = cProtos[0];
                            uint16_t clConst = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[clConst].imm64 = CH_PTAG_CLOSURE | (uint64_t)cCls[0];
                            uint16_t res = t2_splice_inline_call(
                                fb, cFns[0], fs, a, pc + nw, o32, clConst, T2_NONE, 0u, T2_NONE, argNodes, argc
                            );
                            if (res != T2_NONE) {
                                fb_write_var(fb, fb->curBlock, a, res);
                                inlined = 1;
                            }
                        } else {
                            /* 2..4-way polymorphic (shape, proto) switch! */
                            uint16_t defBlk = t2_new_block(f);
                            uint16_t mergeBlk = t2_new_block(f);
                            uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_SHAPE, T2_TY_VOID, 0u, T2_NONE);
                            uint16_t caseOff = t2_alloc_extra(f, nCand * 3u);
                            uint16_t srcBlk = fb->curBlock;
                            uint16_t polyRets[4], polyPreds[4];
                            uint32_t nPolyRets = 0;
                            if (!f->fail) {
                                f->nodes[sw].in[0] = o32;
                                f->nodes[sw].imm0 = defBlk;
                                f->nodes[sw].imm1 = nCand;
                                f->nodes[sw].extraOff = caseOff;
                                f->nodes[sw].extraLen = (uint16_t)(nCand * 3u);
                                t2_add_edge(f, srcBlk, defBlk);
                                fb->sealed[defBlk] = 1u;
                                t2_emit(f, defBlk, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);

                                for (uint32_t k = 0; k < nCand && !f->fail; k++) {
                                    uint16_t cb = t2_new_block(f);
                                    f->extraPool[caseOff + k * 3u] = cShapes[k];
                                    f->extraPool[caseOff + k * 3u + 1u] = cProtos[k];
                                    f->extraPool[caseOff + k * 3u + 2u] = cb;
                                    t2_add_edge(f, srcBlk, cb);
                                    fb->sealed[cb] = 1u;
                                    fb->curBlock = cb;
                                    uint16_t clConst = t2_emit(f, cb, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                                    f->nodes[clConst].imm64 = CH_PTAG_CLOSURE | (uint64_t)cCls[k];
                                    uint16_t res = t2_splice_inline_call(
                                        fb, cFns[k], fs, a, pc + nw, o32, clConst, T2_NONE, 0u, T2_NONE, argNodes, argc
                                    );
                                    if (res == T2_NONE) { f->fail = 1; break; }
                                    uint16_t endBlk = fb->curBlock;
                                    uint16_t jj = t2_emit(f, endBlk, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                                    f->nodes[jj].imm0 = mergeBlk;
                                    t2_add_edge(f, endBlk, mergeBlk);
                                    polyPreds[nPolyRets] = endBlk;
                                    polyRets[nPolyRets] = res;
                                    nPolyRets++;
                                }
                                if (!f->fail) {
                                    fb->sealed[mergeBlk] = 1u;
                                    fb->bypassPred[mergeBlk] = srcBlk;
                                    fb->curBlock = mergeBlk;
                                    uint16_t phi = t2_alloc_node(f, T2_PHI, T2_TY_UNKNOWN, 0u, T2_NONE);
                                    t2_prepend_node(f, mergeBlk, phi);
                                    uint16_t po = t2_alloc_extra(f, nPolyRets * 2u);
                                    if (!f->fail) {
                                        f->nodes[phi].extraOff = po;
                                        f->nodes[phi].extraLen = (uint16_t)(nPolyRets * 2u);
                                        for (uint32_t k = 0; k < nPolyRets; k++) {
                                            f->extraPool[po + k * 2u] = polyPreds[k];
                                            f->extraPool[po + k * 2u + 1u] = polyRets[k];
                                        }
                                        fb_write_var(fb, mergeBlk, a, phi);
                                        inlined = 1;
                                    }
                                }
                            }
                        }
                    }
                }

                /* 4. Non-inlined mono/same-target-poly proto, own, or array-proto method -> direct T2_CALL */
                if (!inlined && fm->ics != NULL && icIdx < fm->numIcs) {
                    const ChPic4 *pic = &fm->ics[icIdx];
                    ChPicEntry e0 = pic->entries[0];
                    uint32_t ek0 = e0.kindEpoch & 0xFFu;
                    uint32_t dShapes[4], dProtos[4], dCls[4], dFns[4];
                    uint32_t dN = 0, dAll = 0;
                    int dHasMega = 0, dSameTarget = 1;
                    for (uint32_t k = 0; k < 4u; k++) {
                        ChPicEntry ek = pic->entries[k];
                        if (ek.shapeId == CH_PIC_MEGA_SENTINEL) { dHasMega = 1; break; }
                        if (ek.shapeId == 0u || (ek.kindEpoch & 0xFFu) == CH_PIC_EMPTY) break;
                        dAll++;
                        uint32_t po = 0, clo = 0, fn = 0;
                        if (t2_resolve_proto_method_entry(vm, &ek, &po, &clo, &fn)) {
                            if (dN > 0u && (po != dProtos[0] || clo != dCls[0] || fn != dFns[0])) dSameTarget = 0;
                            dShapes[dN] = ek.shapeId;
                            dProtos[dN] = po;
                            dCls[dN] = clo;
                            dFns[dN] = fn;
                            dN++;
                        }
                    }
                    if (!dHasMega && dN > 0u && dN == dAll && dSameTarget) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, recvV, fs);
                        if (dN == 1u) {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = dShapes[0];
                        } else {
                            uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE_SET, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gs].in[0] = o32;
                            f->nodes[gs].imm0 = dShapes[0]; f->nodes[gs].imm1 = dShapes[1];
                            uint32_t s2 = (dN > 2u) ? dShapes[2] : 0u;
                            uint32_t s3 = (dN > 3u) ? dShapes[3] : 0u;
                            f->nodes[gs].imm64 = ((uint64_t)s3 << 32) | (uint64_t)s2;
                        }
                        uint16_t gp = t2_emit(f, fb->curBlock, T2_GUARD_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gp].in[0] = o32; f->nodes[gp].imm0 = dProtos[0];
                        uint16_t clConst = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                        f->nodes[clConst].imm64 = CH_PTAG_CLOSURE | (uint64_t)dCls[0];
                        uint16_t thisAny = fb_as_any(fb, o32);
                        uint16_t boxedArgs[32];
                        for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                        uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[cn].in[0] = clConst;
                        f->nodes[cn].in[1] = thisAny;
                        f->nodes[cn].imm0 = argc;
                        f->nodes[cn].imm1 = dFns[0];
                        if (argc > 0u) {
                            uint16_t ao = t2_alloc_extra(f, argc);
                            if (!f->fail) {
                                f->nodes[cn].extraOff = ao;
                                f->nodes[cn].extraLen = (uint16_t)argc;
                                for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                            }
                        }
                        fb_write_var(fb, fb->curBlock, a, cn);
                        inlined = 1;
                    } else if (!dHasMega && dN >= 2u && dN == dAll) {
                        /* Polymorphic 2..4-way non-inlined devirtualized dispatch:
                         * switch on (shape, proto) to pick the closure constant, then merge into ONE T2_CALL! */
                        uint16_t fs = fb_capture_fs(fb, pc);
                        fb_emit_guard_epoch(fb, fs);
                        uint16_t o32 = fb_as_obj32(fb, recvV, fs);
                        uint16_t thisAny = fb_as_any(fb, o32);
                        uint16_t boxedArgs[32];
                        for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                        uint16_t defBlk = t2_new_block(f);
                        uint16_t mergeBlk = t2_new_block(f);
                        uint16_t sw = t2_emit(f, fb->curBlock, T2_SWITCH_SHAPE, T2_TY_VOID, 0u, T2_NONE);
                        uint16_t caseOff = t2_alloc_extra(f, dN * 3u);
                        uint16_t clPhi = t2_alloc_node(f, T2_PHI, T2_TY_ANY, 0u, T2_NONE);
                        uint16_t phiOff = t2_alloc_extra(f, dN * 2u);
                        if (!f->fail) {
                            t2_prepend_node(f, mergeBlk, clPhi);
                            f->nodes[sw].in[0] = o32;
                            f->nodes[sw].imm0 = defBlk;
                            f->nodes[sw].imm1 = dN;
                            f->nodes[sw].extraOff = caseOff;
                            f->nodes[sw].extraLen = (uint16_t)(dN * 3u);
                            f->nodes[clPhi].extraOff = phiOff;
                            f->nodes[clPhi].extraLen = (uint16_t)(dN * 2u);
                            uint16_t srcBlk = fb->curBlock;
                            t2_add_edge(f, srcBlk, defBlk);
                            fb->sealed[defBlk] = 1u;
                            t2_emit(f, defBlk, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                            for (uint32_t k = 0; k < dN && !f->fail; k++) {
                                uint16_t cb = t2_new_block(f);
                                if (f->fail) break;
                                f->extraPool[caseOff + k * 3u] = dShapes[k];
                                f->extraPool[caseOff + k * 3u + 1u] = dProtos[k];
                                f->extraPool[caseOff + k * 3u + 2u] = cb;
                                t2_add_edge(f, srcBlk, cb);
                                fb->sealed[cb] = 1u;
                                uint16_t clConst = t2_emit(f, cb, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                                f->nodes[clConst].imm64 = CH_PTAG_CLOSURE | (uint64_t)dCls[k];
                                uint16_t jj = t2_emit(f, cb, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                                f->nodes[jj].imm0 = mergeBlk;
                                t2_add_edge(f, cb, mergeBlk);
                                f->extraPool[phiOff + k * 2u] = cb;
                                f->extraPool[phiOff + k * 2u + 1u] = clConst;
                            }
                            if (!f->fail) {
                                fb->sealed[mergeBlk] = 1u;
                                fb->bypassPred[mergeBlk] = srcBlk;
                                fb->curBlock = mergeBlk;
                                uint16_t cn = t2_emit(f, mergeBlk, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                                f->nodes[cn].in[0] = clPhi;
                                f->nodes[cn].in[1] = thisAny;
                                f->nodes[cn].imm0 = argc;
                                f->nodes[cn].imm1 = UINT32_MAX;
                                if (argc > 0u) {
                                    uint16_t ao = t2_alloc_extra(f, argc);
                                    if (!f->fail) {
                                        f->nodes[cn].extraOff = ao;
                                        f->nodes[cn].extraLen = (uint16_t)argc;
                                        for (uint32_t ai = 0; ai < argc; ai++) f->extraPool[ao + ai] = boxedArgs[ai];
                                    }
                                }
                                fb_write_var(fb, mergeBlk, a, cn);
                                inlined = 1;
                            }
                        }
                    } else if (pic->entries[1].shapeId == 0u && ek0 == CH_PIC_OWN_INLINE &&
                               !CH_SHAPE_IS_DICT(e0.shapeId) && e0.shapeId != 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        uint16_t o32 = fb_as_obj32(fb, recvV, fs);
                        uint16_t gs = t2_emit(f, fb->curBlock, T2_GUARD_SHAPE, T2_TY_VOID, T2F_DEOPT, fs);
                        f->nodes[gs].in[0] = o32; f->nodes[gs].imm0 = e0.shapeId;
                        uint16_t clLd = t2_emit(f, fb->curBlock, T2_LOAD_SLOT, T2_TY_ANY, 0u, T2_NONE);
                        f->nodes[clLd].in[0] = o32; f->nodes[clLd].imm0 = e0.slot;
                        f->nodes[clLd].imm1 = t2_global_atom(fm, localAtom);
                        uint16_t thisAny = fb_as_any(fb, o32);
                        uint16_t boxedArgs[32];
                        for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                        uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[cn].in[0] = clLd;
                        f->nodes[cn].in[1] = thisAny;
                        f->nodes[cn].imm0 = argc;
                        f->nodes[cn].imm1 = UINT32_MAX;
                        if (argc > 0u) {
                            uint16_t ao = t2_alloc_extra(f, argc);
                            if (!f->fail) {
                                f->nodes[cn].extraOff = ao;
                                f->nodes[cn].extraLen = (uint16_t)argc;
                                for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                            }
                        }
                        fb_write_var(fb, fb->curBlock, a, cn);
                        inlined = 1;
                    } else if (pic->entries[1].shapeId == 0u && ek0 == CH_PIC_ARRAY_PROTO_INLINE &&
                               (e0.kindEpoch >> 8) == vm->picEpoch && e0.aux != 0u && e0.aux >= vm->nurseryEnd &&
                               !CH_SHAPE_IS_DICT(e0.shapeId)) {
                        ChObjectCell aho;
                        memcpy(&aho, vm->cageBase + e0.aux, sizeof(aho));
                        if (aho.header.kind == CH_CELL_OBJECT && aho.header.extra == e0.shapeId &&
                            e0.slot < aho.header.aux) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t recvAny = fb_as_any(fb, recvV);
                            uint16_t ga = t2_emit(f, fb->curBlock, T2_GUARD_ARRAY_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[ga].in[0] = recvAny;
                            f->nodes[ga].imm0 = e0.aux;
                            f->nodes[ga].imm1 = e0.shapeId;
                            uint16_t fnLd = t2_emit(f, fb->curBlock, T2_LOAD_HOLDER_SLOT, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[fnLd].imm0 = e0.aux;
                            f->nodes[fnLd].imm1 = e0.slot;

                            /* Specialized inline Array.prototype.push(x) when result is dead & protos pristine! */
                            uint64_t nextLive = (pc + nw < codeLen) ? fb->liveIn[pc + nw] : 0u;
                            int dstDead = (((nextLive >> a) & 1u) == 0u);
                            int didFastPush = 0;
                            if (argc == 1u && dstDead && vm->arrayPushNativeId != 0u &&
                                e0.aux == vm->arrayProto && e0.shapeId == vm->safeArrayProtoShape &&
                                aho.proto == vm->objectProto && vm->objectProto != 0u) {
                                ChObjectCell opo;
                                memcpy(&opo, vm->cageBase + vm->objectProto, sizeof(opo));
                                if (opo.header.kind == CH_CELL_OBJECT &&
                                    opo.header.extra == vm->safeObjectProtoShape && opo.proto == 0u) {
                                    uint32_t fnSv = 0u;
                                    memcpy(&fnSv, vm->cageBase + e0.aux + sizeof(ChObjectCell) + e0.slot * 4u, 4u);
                                    if ((fnSv & CH_STAG_MASK) == CH_STAG_OBJECT && fnSv >= vm->nurseryEnd) {
                                        ChCellHeader fnHdr;
                                        memcpy(&fnHdr, vm->cageBase + fnSv, sizeof(fnHdr));
                                        if (fnHdr.kind == CH_CELL_NATIVE_FN &&
                                            fnHdr.extra == vm->arrayPushNativeId &&
                                            (fnHdr.flags & CH_FLAG_JSI_HOST_FN) == 0u) {
                                            uint16_t geq = t2_emit(f, fb->curBlock, T2_GUARD_EQ_VAL, T2_TY_VOID, T2F_DEOPT, fs);
                                            f->nodes[geq].in[0] = fnLd;
                                            f->nodes[geq].imm64 = CH_PTAG_OBJECT | (uint64_t)fnSv;
                                            uint16_t vAny = fb_as_any(fb, argNodes[0]);
                                            uint16_t ap = t2_emit(f, fb->curBlock, T2_ARRAY_PUSH, T2_TY_VOID,
                                                                  T2F_SAFEPOINT | T2F_SIDE_EFF | T2F_DEOPT, fs);
                                            f->nodes[ap].in[0] = recvAny;
                                            f->nodes[ap].in[1] = vAny;
                                            f->nodes[ap].imm0 = 1u; /* Array.prototype.push checked mode */
                                            fb_write_var(fb, fb->curBlock, a, fb->constUndef);
                                            didFastPush = 1;
                                            inlined = 1;
                                        }
                                    }
                                }
                            }
                            if (!didFastPush) {
                                uint16_t boxedArgs[32];
                                for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                                uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                                f->nodes[cn].in[0] = fnLd;
                                f->nodes[cn].in[1] = recvAny;
                                f->nodes[cn].imm0 = argc;
                                f->nodes[cn].imm1 = UINT32_MAX;
                                if (argc > 0u) {
                                    uint16_t ao = t2_alloc_extra(f, argc);
                                    if (!f->fail) {
                                        f->nodes[cn].extraOff = ao;
                                        f->nodes[cn].extraLen = (uint16_t)argc;
                                        for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                                    }
                                }
                                fb_write_var(fb, fb->curBlock, a, cn);
                                inlined = 1;
                            }
                        }
                    } else if (pic->entries[1].shapeId == 0u &&
                               (ek0 == CH_PIC_CLOSURE_PROTO_INLINE || ek0 == CH_PIC_FN_PROTO_INLINE) &&
                               (e0.kindEpoch >> 8) == vm->picEpoch && e0.aux != 0u && e0.aux >= vm->nurseryEnd &&
                               !CH_SHAPE_IS_DICT(e0.shapeId)) {
                        ChObjectCell fho;
                        memcpy(&fho, vm->cageBase + e0.aux, sizeof(fho));
                        int shapeOk = (ek0 == CH_PIC_CLOSURE_PROTO_INLINE)
                            ? (fho.header.extra == e0.shapeId)
                            : 1;
                        if (fho.header.kind == CH_CELL_OBJECT && shapeOk && e0.slot < fho.header.aux) {
                            uint32_t fnSv = 0u;
                            memcpy(&fnSv, vm->cageBase + e0.aux + sizeof(ChObjectCell) + (size_t)e0.slot * 4u, 4u);
                            int isFnCall = 0;
                            if ((fnSv & CH_STAG_MASK) == CH_STAG_OBJECT && fnSv >= vm->nurseryEnd) {
                                ChCellHeader fnHdr;
                                memcpy(&fnHdr, vm->cageBase + fnSv, sizeof(fnHdr));
                                if (fnHdr.kind == CH_CELL_NATIVE_FN &&
                                    (fnHdr.flags & CH_FLAG_JSI_HOST_FN) == 0u &&
                                    fnHdr.aux == CH_NATIVE_FAST_FN_CALL) {
                                    isFnCall = 1;
                                }
                            }
                            uint16_t fs = fb_capture_fs(fb, pc);
                            fb_emit_guard_epoch(fb, fs);
                            uint16_t recvAny = fb_as_any(fb, recvV);
                            uint16_t gf = t2_emit(f, fb->curBlock, T2_GUARD_FN_PROTO, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gf].in[0] = recvAny;
                            f->nodes[gf].imm0 = e0.aux;
                            f->nodes[gf].imm1 = e0.shapeId;
                            f->nodes[gf].imm64 = (ek0 == CH_PIC_FN_PROTO_INLINE) ? 1u : 0u;
                            uint16_t fnLd = t2_emit(f, fb->curBlock, T2_LOAD_HOLDER_SLOT, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[fnLd].imm0 = e0.aux;
                            f->nodes[fnLd].imm1 = e0.slot;

                            if (isFnCall) {
                                /* Direct devirtualized / inlined Function.prototype.call(thisArg, ...args)! */
                                uint16_t geq = t2_emit(f, fb->curBlock, T2_GUARD_EQ_VAL, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[geq].in[0] = fnLd;
                                f->nodes[geq].imm64 = CH_PTAG_OBJECT | (uint64_t)fnSv;
                                uint16_t callThis = (argc >= 1u) ? argNodes[0] : fb->constUndef;
                                uint32_t callArgc = (argc >= 1u) ? (argc - 1u) : 0u;
                                const uint16_t *callArgs = (argc >= 1u) ? &argNodes[1] : NULL;
                                int didInlCall = 0;
                                uint32_t hintFn = UINT32_MAX;
                                if (rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                                    (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_CLOSURE && (fb->peekSv[rb] & ~7u) != 0u) {
                                    ChCellHeader tch;
                                    memcpy(&tch, vm->cageBase + (fb->peekSv[rb] & ~7u), sizeof(tch));
                                    if (tch.kind == CH_CELL_CLOSURE && (tch.flags & CH_FLAG_CLASS_CTOR) == 0u &&
                                        (tch.extra & CH_UNMAT_FN_BIT) == 0u && tch.extra < vm->numFuncs) {
                                        hintFn = tch.extra;
                                        if (t2_can_inline_fn(fb, hintFn, callArgc)) {
                                            uint16_t gcl = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                                            f->nodes[gcl].in[0] = recvAny;
                                            f->nodes[gcl].imm0 = hintFn;
                                            f->nodes[gcl].imm1 = 1u;
                                            uint16_t res = t2_splice_inline_call(
                                                fb, hintFn, fs, a, pc + nw, callThis, recvAny, T2_NONE, 0u, T2_NONE,
                                                callArgs, callArgc
                                            );
                                            if (res != T2_NONE) {
                                                fb_write_var(fb, fb->curBlock, a, res);
                                                didInlCall = 1;
                                                inlined = 1;
                                            }
                                        }
                                    }
                                }
                                if (!didInlCall && !f->fail) {
                                    uint16_t thisAny = fb_as_any(fb, callThis);
                                    uint16_t boxedArgs[32];
                                    for (uint32_t k = 0; k < callArgc; k++) boxedArgs[k] = fb_as_any(fb, callArgs[k]);
                                    uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                                    f->nodes[cn].in[0] = recvAny;
                                    f->nodes[cn].in[1] = thisAny;
                                    f->nodes[cn].imm0 = callArgc;
                                    f->nodes[cn].imm1 = hintFn;
                                    if (callArgc > 0u) {
                                        uint16_t ao = t2_alloc_extra(f, callArgc);
                                        if (!f->fail) {
                                            f->nodes[cn].extraOff = ao;
                                            f->nodes[cn].extraLen = (uint16_t)callArgc;
                                            for (uint32_t k = 0; k < callArgc; k++) f->extraPool[ao + k] = boxedArgs[k];
                                        }
                                    }
                                    fb_write_var(fb, fb->curBlock, a, cn);
                                    inlined = 1;
                                }
                            } else {
                                uint16_t boxedArgs[32];
                                for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                                uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                                f->nodes[cn].in[0] = fnLd;
                                f->nodes[cn].in[1] = recvAny;
                                f->nodes[cn].imm0 = argc;
                                f->nodes[cn].imm1 = UINT32_MAX;
                                if (argc > 0u) {
                                    uint16_t ao = t2_alloc_extra(f, argc);
                                    if (!f->fail) {
                                        f->nodes[cn].extraOff = ao;
                                        f->nodes[cn].extraLen = (uint16_t)argc;
                                        for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                                    }
                                }
                                fb_write_var(fb, fb->curBlock, a, cn);
                                inlined = 1;
                            }
                        }
                    }
                }

                if (!inlined) {
                    if (fb->inlineDepth > 0u) {
                        uint16_t fs = fb_capture_fs(fb, pc);
                        t2_emit(f, fb->curBlock, T2_DEOPT, T2_TY_VOID, T2F_DEOPT | T2F_PINNED, fs);
                        blockTerminated = 1;
                    } else {
                        uint16_t recvAny = fb_as_any(fb, recvV);
                        uint16_t boxedArgs[32];
                        for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                        uint16_t cm = t2_emit(f, fb->curBlock, T2_CALL_METHOD, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                        f->nodes[cm].in[0] = recvAny;
                        f->nodes[cm].imm0 = argc;
                        uint64_t nextLive = (pc + nw < codeLen) ? fb->liveIn[pc + nw] : 0u;
                        uint32_t deadBit = (((nextLive >> a) & 1u) == 0u) ? 0x80000000u : 0u;
                        f->nodes[cm].imm1 = localAtom | deadBit;
                        f->nodes[cm].imm64 = (fm->ics != NULL && icIdx < fm->numIcs) ? (uint64_t)(uintptr_t)&fm->ics[icIdx] : 0u;
                        if (argc > 0u) {
                            uint16_t ao = t2_alloc_extra(f, argc);
                            if (!f->fail) {
                                f->nodes[cm].extraOff = ao;
                                f->nodes[cm].extraLen = (uint16_t)argc;
                                for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                            }
                        }
                        fb_write_var(fb, fb->curBlock, a, cm);
                    }
                }
                /* Destination register `a` was already cleared above; keep other live local
                 * register peeks intact across argument calls (every use emits runtime guards!). */
                break;
            }

            case CH_OP_CALL: {
                uint16_t calleeV = fb_read_var(fb, fb->curBlock, rb);
                uint16_t argNodes[32];
                uint32_t argc = rc;
                if (argc > 32u) { f->fail = 1; break; }
                for (uint32_t k = 0; k < argc; k++) argNodes[k] = fb_read_var(fb, fb->curBlock, rb + 1u + k);

                int inlined = 0;
                uint32_t hintFnId = UINT32_MAX;
                if (rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                    (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_CLOSURE && (fb->peekSv[rb] & ~7u) != 0u) {
                    ChCellHeader ch;
                    memcpy(&ch, vm->cageBase + (fb->peekSv[rb] & ~7u), sizeof(ch));
                    if (ch.kind == CH_CELL_CLOSURE && (ch.flags & CH_FLAG_CLASS_CTOR) == 0u &&
                        (ch.extra & CH_UNMAT_FN_BIT) == 0u && ch.extra < vm->numFuncs) {
                        hintFnId = ch.extra;
                        if (t2_can_inline_fn(fb, ch.extra, argc)) {
                            uint16_t fs = fb_capture_fs(fb, pc);
                            uint16_t calAny = fb_as_any(fb, calleeV);
                            uint16_t gcl = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                            f->nodes[gcl].in[0] = calAny; f->nodes[gcl].imm0 = ch.extra; f->nodes[gcl].imm1 = 1u;
                            uint16_t res = t2_splice_inline_call(
                                fb, ch.extra, fs, a, pc + nw, fb->constUndef, calAny, T2_NONE, 0u, T2_NONE, argNodes, argc
                            );
                            if (res != T2_NONE) {
                                fb_write_var(fb, fb->curBlock, a, res);
                                inlined = 1;
                            }
                        }
                    }
                }
                if (!inlined) {
                    uint16_t calAny = fb_as_any(fb, calleeV);
                    uint16_t boxedArgs[32];
                    for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                    uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                    f->nodes[cn].in[0] = calAny;
                    f->nodes[cn].in[1] = T2_NONE;
                    f->nodes[cn].imm0 = argc;
                    f->nodes[cn].imm1 = hintFnId;
                    if (argc > 0u) {
                        uint16_t ao = t2_alloc_extra(f, argc);
                        if (!f->fail) {
                            f->nodes[cn].extraOff = ao;
                            f->nodes[cn].extraLen = (uint16_t)argc;
                            for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                        }
                    }
                    fb_write_var(fb, fb->curBlock, a, cn);
                }
                break;
            }

            case CH_OP_CALL_THIS:
            case CH_OP_TAIL_CALL: {
                uint16_t calleeV = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t thisV = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb + 1u));
                uint32_t argc = rc;
                if (argc > 32u) { f->fail = 1; break; }
                uint16_t boxedArgs[32];
                for (uint32_t k = 0; k < argc; k++) {
                    boxedArgs[k] = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb + 2u + k));
                }
                uint16_t cn = t2_emit(f, fb->curBlock, T2_CALL, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[cn].in[0] = calleeV;
                f->nodes[cn].in[1] = thisV;
                f->nodes[cn].imm0 = argc;
                f->nodes[cn].imm1 = UINT32_MAX;
                if (argc > 0u) {
                    uint16_t ao = t2_alloc_extra(f, argc);
                    if (!f->fail) {
                        f->nodes[cn].extraOff = ao;
                        f->nodes[cn].extraLen = (uint16_t)argc;
                        for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                    }
                }
                fb_write_var(fb, fb->curBlock, a, cn);
                break;
            }

            case CH_OP_CONSTRUCT: {
                uint16_t ctorV = fb_read_var(fb, fb->curBlock, rb);
                uint16_t argNodes[32];
                uint32_t argc = rc;
                if (argc > 32u) { f->fail = 1; break; }
                for (uint32_t k = 0; k < argc; k++) argNodes[k] = fb_read_var(fb, fb->curBlock, rb + 1u + k);

                int inlined = 0;
                if (rb < T2_MAX_REGS_FN && fb->peekValid[rb] &&
                    (fb->peekSv[rb] & CH_STAG_MASK) == CH_STAG_CLOSURE && (fb->peekSv[rb] & ~7u) != 0u) {
                    ChClosureCell ccl;
                    memcpy(&ccl, vm->cageBase + (fb->peekSv[rb] & ~7u), sizeof(ccl));
                    if (ccl.header.kind == CH_CELL_CLOSURE && (ccl.header.flags & CH_FLAG_NON_CTOR) == 0u &&
                        (ccl.header.extra & CH_UNMAT_FN_BIT) == 0u && ccl.header.extra < vm->numFuncs &&
                        ccl.env >= vm->nurseryEnd) {
                        uint32_t ctorFnId = ccl.header.extra;
                        const ChFuncMeta *wfm = &vm->funcs[ctorFnId];
                        uint32_t ctorCap = ch_ctor_inline_cap(wfm);
                        if ((wfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) == 0u && ctorCap <= T2_MAX_VOBJ_SLOTS) {
                            uint32_t initIc = 0u, applyIc = 0u, fnProtoShape = 0u;
                            uint8_t returnsInit = 0u;
                            uint16_t applySlot = 0u;
                            if (ch_jit_detect_apply_init_wrapper(vm, wfm, &initIc, &applyIc, &returnsInit, &fnProtoShape, &applySlot)) {
                                /* Class.create() forwarding wrapper -> inline target `initialize` directly! */
                                uint32_t initClOff = 0u, initFnId = 0u;
                                if (ch_aot_lookup_ctor_init_wrapper(vm, vm->cageBase, vm->picEpoch, ccl.env,
                                                                    ctorFnId, wfm, initIc, applyIc,
                                                                    &initClOff, &initFnId) &&
                                    initClOff >= vm->nurseryEnd && t2_can_inline_fn(fb, initFnId, argc) &&
                                    (returnsInit != 0u || t2_fn_returns_prim_only(&vm->funcs[initFnId]))) {
                                    uint16_t fs = fb_capture_fs(fb, pc);
                                    uint16_t ctorAny = fb_as_any(fb, ctorV);
                                    fb_emit_guard_epoch(fb, fs);
                                    uint16_t gfn = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                                    f->nodes[gfn].in[0] = ctorAny; f->nodes[gfn].imm0 = ctorFnId; f->nodes[gfn].imm1 = 0u;
                                    uint16_t genv = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_ENV, T2_TY_VOID, T2F_DEOPT, fs);
                                    f->nodes[genv].in[0] = ctorAny; f->nodes[genv].imm0 = ccl.env;
                                    uint16_t gnp = t2_emit(f, fb->curBlock, T2_GUARD_CL_NOPAD, T2_TY_VOID, T2F_DEOPT, fs);
                                    f->nodes[gnp].imm0 = initClOff;
                                    uint16_t inst = t2_emit(f, fb->curBlock, T2_NEW_OBJ, T2_TY_OBJ32, T2F_SAFEPOINT | T2F_FRESH_OBJ, T2_NONE);
                                    f->nodes[inst].in[0] = T2_NONE;
                                    f->nodes[inst].imm0 = ctorCap;
                                    f->nodes[inst].imm1 = 0u;
                                    f->nodes[inst].imm64 = ccl.env;
                                    uint16_t initClConst = t2_emit(f, fb->curBlock, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
                                    f->nodes[initClConst].imm64 = CH_PTAG_CLOSURE | (uint64_t)initClOff;
                                    uint16_t res = t2_splice_inline_call(
                                        fb, initFnId, fs, a, pc + nw, inst, initClConst, ctorAny, 1u, inst, argNodes, argc
                                    );
                                    if (res != T2_NONE) {
                                        fb_write_var(fb, fb->curBlock, a, res);
                                        inlined = 1;
                                    }
                                }
                            } else if (t2_can_inline_fn(fb, ctorFnId, argc)) {
                                uint16_t fs = fb_capture_fs(fb, pc);
                                uint16_t ctorAny = fb_as_any(fb, ctorV);
                                fb_emit_guard_epoch(fb, fs);
                                uint16_t gfn = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_FN, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[gfn].in[0] = ctorAny; f->nodes[gfn].imm0 = ctorFnId; f->nodes[gfn].imm1 = 0u;
                                uint16_t genv = t2_emit(f, fb->curBlock, T2_GUARD_CLOSURE_ENV, T2_TY_VOID, T2F_DEOPT, fs);
                                f->nodes[genv].in[0] = ctorAny; f->nodes[genv].imm0 = ccl.env;
                                uint16_t inst = t2_emit(f, fb->curBlock, T2_NEW_OBJ, T2_TY_OBJ32, T2F_SAFEPOINT | T2F_FRESH_OBJ, T2_NONE);
                                f->nodes[inst].in[0] = T2_NONE;
                                f->nodes[inst].imm0 = ctorCap;
                                f->nodes[inst].imm1 = 0u;
                                f->nodes[inst].imm64 = ccl.env;
                                uint16_t res = t2_splice_inline_call(
                                    fb, ctorFnId, fs, a, pc + nw, inst, ctorAny, ctorAny, 1u, inst, argNodes, argc
                                );
                                if (res != T2_NONE) {
                                    fb_write_var(fb, fb->curBlock, a, res);
                                    inlined = 1;
                                }
                            }
                        }
                    }
                }
                if (!inlined) {
                    uint16_t ctorAny = fb_as_any(fb, ctorV);
                    uint16_t boxedArgs[32];
                    for (uint32_t k = 0; k < argc; k++) boxedArgs[k] = fb_as_any(fb, argNodes[k]);
                    uint16_t cn = t2_emit(f, fb->curBlock, T2_CONSTRUCT, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                    f->nodes[cn].in[0] = ctorAny;
                    f->nodes[cn].imm0 = argc;
                    if (argc > 0u) {
                        uint16_t ao = t2_alloc_extra(f, argc);
                        if (!f->fail) {
                            f->nodes[cn].extraOff = ao;
                            f->nodes[cn].extraLen = (uint16_t)argc;
                            for (uint32_t k = 0; k < argc; k++) f->extraPool[ao + k] = boxedArgs[k];
                        }
                    }
                    fb_write_var(fb, fb->curBlock, a, cn);
                }
                break;
            }

            case CH_OP_TYPEOF: {
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_TYPEOF, T2_TY_ANY, T2F_SAFEPOINT, T2_NONE);
                f->nodes[n].in[0] = vAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_INSTANCEOF: {
                uint16_t lAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t rAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rc));
                uint16_t n = t2_emit(f, fb->curBlock, T2_INSTANCEOF, T2_TY_BOOL, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = lAny;
                f->nodes[n].in[1] = rAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_SET_PROTO: {
                uint16_t oAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t pAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t n = t2_emit(f, fb->curBlock, T2_SET_PROTO, T2_TY_VOID, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = oAny;
                f->nodes[n].in[1] = pAny;
                break;
            }

            case CH_OP_SUPER_INIT: {
                uint16_t lAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rb));
                uint16_t rAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, rc));
                uint16_t n = t2_emit(f, fb->curBlock, T2_SUPER_INIT, T2_TY_ANY, T2F_SAFEPOINT | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = lAny;
                f->nodes[n].in[1] = rAny;
                fb_write_var(fb, fb->curBlock, a, n);
                break;
            }

            case CH_OP_RET: {
                uint16_t rv = fb_read_var(fb, fb->curBlock, a);
                if (fb->inlineDepth == 0u) {
                    uint16_t n = t2_emit(f, fb->curBlock, T2_RETURN, T2_TY_VOID, T2F_PINNED, T2_NONE);
                    f->nodes[n].in[0] = rv;
                } else {
                    if (fb->isCtor) {
                        uint8_t rty = f->nodes[rv].type;
                        int knownPrim = (rty == T2_TY_F64 || rty == T2_TY_I32 || rty == T2_TY_BOOL ||
                                         (f->nodes[rv].op == T2_CONST_ANY &&
                                          !ch_is_object(f->nodes[rv].imm64) && !ch_is_closure(f->nodes[rv].imm64)));
                        if (knownPrim) {
                            rv = fb->ctorInstNode;
                        } else if (rty != T2_TY_OBJ32) {
                            uint16_t rAny = fb_as_any(fb, rv);
                            uint16_t cr = t2_emit(f, fb->curBlock, T2_CTOR_RET, T2_TY_ANY, 0u, T2_NONE);
                            f->nodes[cr].in[0] = rAny;
                            f->nodes[cr].in[1] = fb->ctorInstNode;
                            rv = cr;
                        }
                    }
                    if (fb->numRets >= 32u) { f->fail = 1; break; }
                    fb->retPreds[fb->numRets] = fb->curBlock;
                    fb->retVals[fb->numRets] = rv;
                    fb->numRets++;
                    uint16_t j = t2_emit(f, fb->curBlock, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
                    f->nodes[j].imm0 = fb->retMergeBlock;
                    t2_add_edge(f, fb->curBlock, fb->retMergeBlock);
                }
                blockTerminated = 1;
                break;
            }

            case CH_OP_THROW: {
                uint16_t vAny = fb_as_any(fb, fb_read_var(fb, fb->curBlock, a));
                uint16_t n = t2_emit(f, fb->curBlock, T2_THROW, T2_TY_VOID, T2F_PINNED | T2F_SIDE_EFF, T2_NONE);
                f->nodes[n].in[0] = vAny;
                blockTerminated = 1;
                break;
            }

            default:
                f->fail = 1;
                break;
        }
        pc += nw;
    }

    if (!f->fail && !blockTerminated) {
        if (fb->inlineDepth == 0u) {
            uint16_t n = t2_emit(f, fb->curBlock, T2_RETURN, T2_TY_VOID, T2F_PINNED, T2_NONE);
            f->nodes[n].in[0] = fb->constUndef;
        } else {
            if (fb->numRets >= 32u) { f->fail = 1; return 0; }
            fb->retPreds[fb->numRets] = fb->curBlock;
            fb->retVals[fb->numRets] = fb->isCtor ? fb->ctorInstNode : fb->constUndef;
            fb->numRets++;
            uint16_t j = t2_emit(f, fb->curBlock, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
            f->nodes[j].imm0 = fb->retMergeBlock;
            t2_add_edge(f, fb->curBlock, fb->retMergeBlock);
        }
    }

    /* Seal all blocks owned by this frame now that every CFG edge has been added */
    for (uint32_t bi = 0; bi < fb->numFrameBlocks && !f->fail; bi++) {
        fb_seal_block(fb, fb->frameBlocks[bi]);
    }
    return !f->fail;
}

/* Uniform PHI type resolution: fixed-point meet over all T2_PHI nodes + edge conversion insertion. */
static uint8_t t2_type_meet(uint8_t a, uint8_t b) {
    if (a == T2_TY_UNKNOWN) return b;
    if (b == T2_TY_UNKNOWN) return a;
    if (a == b) return a;
    if ((a == T2_TY_I32 && b == T2_TY_F64) || (a == T2_TY_F64 && b == T2_TY_I32)) return T2_TY_F64;
    return T2_TY_ANY;
}

static void t2_resolve_phi_types(T2Func *f) {
    if (f->fail) return;
    int changed = 1;
    uint32_t iter = 0;
    while (changed && iter++ < 32u) {
        changed = 0;
        for (uint32_t id = 0; id < f->numNodes; id++) {
            T2Node *n = &f->nodes[id];
            if ((n->flags & T2F_DEAD) != 0u || n->op != T2_PHI) continue;
            uint8_t ty = T2_TY_UNKNOWN;
            for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                uint16_t opId = (uint16_t)f->extraPool[n->extraOff + i + 1u];
                if (opId == id) continue;
                ty = t2_type_meet(ty, f->nodes[opId].type);
            }
            if (ty != n->type) {
                n->type = ty;
                changed = 1;
            }
        }
    }
    /* Default any purely self-referential unresolved PHI to ANY */
    for (uint32_t id = 0; id < f->numNodes; id++) {
        T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) == 0u && n->op == T2_PHI && n->type == T2_TY_UNKNOWN) {
            n->type = T2_TY_ANY;
        }
    }
    /* Insert edge conversions in predecessor blocks for any PHI operand whose type differs */
    uint32_t origNodes = f->numNodes;
    for (uint32_t id = 0; id < origNodes && !f->fail; id++) {
        T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) != 0u || n->op != T2_PHI) continue;
        uint8_t targetTy = n->type;
        for (uint16_t i = 0; i < n->extraLen && !f->fail; i += 2u) {
            uint16_t predBlk = (uint16_t)f->extraPool[n->extraOff + i];
            uint16_t opId = (uint16_t)f->extraPool[n->extraOff + i + 1u];
            uint8_t opTy = f->nodes[opId].type;
            if (opTy == targetTy) continue;
            uint16_t convOp = T2_NOP;
            if (targetTy == T2_TY_F64 && opTy == T2_TY_I32) convOp = T2_I32_TO_F64;
            else if (targetTy == T2_TY_ANY) {
                convOp = (opTy == T2_TY_F64) ? T2_BOX_F64
                       : (opTy == T2_TY_I32) ? T2_BOX_I32
                       : (opTy == T2_TY_BOOL) ? T2_BOX_BOOL
                       : T2_BOX_OBJ32;
            }
            if (convOp != T2_NOP) {
                uint16_t c = t2_alloc_node(f, convOp, targetTy, 0u, T2_NONE);
                if (f->fail) break;
                f->nodes[c].in[0] = opId;
                /* Insert right before predBlk's terminator */
                uint16_t term = f->blocks[predBlk].tail;
                if (term != T2_NONE && t2_is_terminator(f->nodes[term].op)) {
                    t2_insert_before(f, predBlk, term, c);
                } else {
                    t2_append_node(f, predBlk, c);
                }
                f->extraPool[n->extraOff + i + 1u] = c;
            }
        }
    }
    /* Fix any node consuming a PHI whose type resolved to F64/I32/BOOL/OBJ32 when expecting ANY */
    uint32_t curNodes = f->numNodes;
    for (uint32_t id = 0; id < curNodes && !f->fail; id++) {
        T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) != 0u || n->block == T2_NONE) continue;
        /* Check ops that strictly require T2_TY_ANY inputs (calls, generic ops, guards, etc.) */
        if (n->op == T2_GUARD_OBJ || n->op == T2_UNBOX_F64 || n->op == T2_UNBOX_I32 ||
            n->op == T2_GUARD_CLOSURE_FN || n->op == T2_GUARD_CLOSURE_ENV || n->op == T2_GUARD_EQ_VAL ||
            n->op == T2_LOAD_CLOSURE_PROTO || n->op == T2_LOAD_FN_OWN_SLOT || n->op == T2_GUARD_ARRAY_PROTO ||
            n->op == T2_IS_NULLISH || n->op == T2_ANY_STRICT_EQ || n->op == T2_GENERIC_ADD ||
            n->op == T2_GENERIC_CONCAT3 || n->op == T2_GENERIC_BINOP || n->op == T2_GENERIC_UNOP ||
            n->op == T2_GENERIC_CMP || n->op == T2_GET_PROP_GENERIC || n->op == T2_SET_PROP_GENERIC ||
            n->op == T2_SET_GLOBAL_GENERIC || n->op == T2_GET_LENGTH || n->op == T2_ARRAY_PUSH ||
            n->op == T2_TYPEOF || n->op == T2_INSTANCEOF || n->op == T2_SET_PROTO ||
            n->op == T2_SUPER_INIT || n->op == T2_LOAD_CELL || n->op == T2_STORE_CELL ||
            n->op == T2_NEW_CELL || n->op == T2_SET_CL_UPVAL || n->op == T2_THROW ||
            n->op == T2_SWITCH_INT || n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
            for (int k = 0; k < 3; k++) {
                uint16_t inp = n->in[k];
                if (inp == T2_NONE) continue;
                uint8_t ity = f->nodes[inp].type;
                if (ity == T2_TY_ANY) continue;
                if (n->op == T2_GUARD_OBJ && ity == T2_TY_OBJ32) continue; /* handled by simplify */
                if ((n->op == T2_UNBOX_F64) && (ity == T2_TY_F64 || ity == T2_TY_I32)) continue;
                uint16_t cop = (ity == T2_TY_F64) ? T2_BOX_F64
                             : (ity == T2_TY_I32) ? T2_BOX_I32
                             : (ity == T2_TY_BOOL) ? T2_BOX_BOOL : T2_BOX_OBJ32;
                uint16_t c = t2_alloc_node(f, cop, T2_TY_ANY, 0u, T2_NONE);
                if (f->fail) break;
                f->nodes[c].in[0] = inp;
                t2_insert_before(f, n->block, (uint16_t)id, c);
                n->in[k] = c;
            }
            if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
                for (uint16_t k = 0; k < n->extraLen; k++) {
                    uint16_t inp = (uint16_t)f->extraPool[n->extraOff + k];
                    uint8_t ity = f->nodes[inp].type;
                    if (ity == T2_TY_ANY) continue;
                    uint16_t cop = (ity == T2_TY_F64) ? T2_BOX_F64
                                 : (ity == T2_TY_I32) ? T2_BOX_I32
                                 : (ity == T2_TY_BOOL) ? T2_BOX_BOOL : T2_BOX_OBJ32;
                    uint16_t c = t2_alloc_node(f, cop, T2_TY_ANY, 0u, T2_NONE);
                    if (f->fail) break;
                    f->nodes[c].in[0] = inp;
                    t2_insert_before(f, n->block, (uint16_t)id, c);
                    f->extraPool[n->extraOff + k] = c;
                }
            }
        }
    }
}

/* =========================================================================
 * Section 4: CFG Analysis (RPO, Dominators, Natural Loops, Critical Edges)
 * ========================================================================= */

static void t2_remap_all_refs(T2Func *f, const uint16_t *remap) {
    /* Resolve transitive forwarding chains in place via local copy */
    for (uint32_t id = 0; id < f->numNodes; id++) {
        T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) != 0u) continue;
        for (int k = 0; k < 3; k++) {
            uint16_t v = n->in[k];
            if (v != T2_NONE && remap[v] != v) n->in[k] = remap[v];
        }
        if (n->op == T2_PHI) {
            for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                uint16_t v = (uint16_t)f->extraPool[n->extraOff + i + 1u];
                if (v != T2_NONE && remap[v] != v) f->extraPool[n->extraOff + i + 1u] = remap[v];
            }
        } else if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
            for (uint16_t i = 0; i < n->extraLen; i++) {
                uint16_t v = (uint16_t)f->extraPool[n->extraOff + i];
                if (v != T2_NONE && remap[v] != v) f->extraPool[n->extraOff + i] = remap[v];
            }
        }
    }
    for (uint32_t i = 0; i < f->numFsRegs; i++) {
        uint16_t v = f->fsRegs[i].nodeId;
        if (v != T2_NONE && remap[v] != v) f->fsRegs[i].nodeId = remap[v];
    }
    for (uint32_t i = 0; i < f->numFrameStates; i++) {
        T2FrameState *fs = &f->frameStates[i];
        if (fs->thisValNode != T2_NONE && remap[fs->thisValNode] != fs->thisValNode) fs->thisValNode = remap[fs->thisValNode];
        if (fs->closureNode != T2_NONE && remap[fs->closureNode] != fs->closureNode) fs->closureNode = remap[fs->closureNode];
        if (fs->newTargetNode != T2_NONE && remap[fs->newTargetNode] != fs->newTargetNode) fs->newTargetNode = remap[fs->newTargetNode];
    }
    for (uint32_t i = 0; i < f->numFsVObjs; i++) {
        T2FsVObj *vo = &f->fsVObjs[i];
        if (vo->protoNodeId != T2_NONE && remap[vo->protoNodeId] != vo->protoNodeId) vo->protoNodeId = remap[vo->protoNodeId];
        for (uint16_t s = 0; s < vo->numSlots; s++) {
            uint16_t v = vo->slotNodes[s];
            if (v != T2_NONE && remap[v] != v) vo->slotNodes[s] = remap[v];
        }
    }
}

static void t2_rebuild_cfg_edges(T2Func *f) {
    for (uint32_t b = 0; b < f->numBlocks; b++) {
        f->blocks[b].numPreds = 0;
        f->blocks[b].numSuccs = 0;
    }
    for (uint32_t b = 0; b < f->numBlocks; b++) {
        uint16_t tail = f->blocks[b].tail;
        if (tail == T2_NONE) continue;
        T2Node *tn = &f->nodes[tail];
        if (tn->op == T2_JUMP) {
            t2_add_edge(f, (uint16_t)b, (uint16_t)tn->imm0);
        } else if (tn->op == T2_BRANCH) {
            t2_add_edge(f, (uint16_t)b, (uint16_t)tn->imm0);
            t2_add_edge(f, (uint16_t)b, (uint16_t)tn->imm1);
        } else if (tn->op == T2_SWITCH_SHAPE) {
            for (uint32_t i = 0; i < tn->imm1; i++) {
                t2_add_edge(f, (uint16_t)b, (uint16_t)f->extraPool[tn->extraOff + i * 3u + 2u]);
            }
            t2_add_edge(f, (uint16_t)b, (uint16_t)tn->imm0);
        } else if (tn->op == T2_SWITCH_INT) {
            for (uint32_t i = 0; i < tn->extraLen; i++) {
                t2_add_edge(f, (uint16_t)b, (uint16_t)f->extraPool[tn->extraOff + i]);
            }
        }
    }
}

static void t2_dfs_rpo(T2Func *f, uint16_t b, uint8_t *vis, uint16_t *post, uint32_t *postLen) {
    vis[b] = 1u;
    T2Block *blk = &f->blocks[b];
    for (uint16_t i = 0; i < blk->numSuccs; i++) {
        uint16_t s = blk->succs[i];
        if (!vis[s]) t2_dfs_rpo(f, s, vis, post, postLen);
    }
    post[(*postLen)++] = b;
}

static int t2_dominates(const T2Func *f, uint16_t dom, uint16_t node) {
    uint16_t cur = node;
    uint32_t guard = 0;
    while (cur != T2_NONE && guard++ < T2_MAX_BLOCKS) {
        if (cur == dom) return 1;
        if (cur == 0u) break;
        cur = f->blocks[cur].idom;
    }
    return 0;
}

static uint16_t t2_dom_intersect(const T2Func *f, uint16_t b1, uint16_t b2) {
    uint16_t f1 = b1, f2 = b2;
    while (f1 != f2) {
        while (f->blocks[f1].rpoIdx > f->blocks[f2].rpoIdx) f1 = f->blocks[f1].idom;
        while (f->blocks[f2].rpoIdx > f->blocks[f1].rpoIdx) f2 = f->blocks[f2].idom;
    }
    return f1;
}

static void t2_analyze_cfg(T2Func *f) {
    if (f->fail || f->numBlocks == 0u) return;
    t2_rebuild_cfg_edges(f);
    if (f->fail) return;

    uint8_t vis[T2_MAX_BLOCKS];
    uint16_t post[T2_MAX_BLOCKS];
    uint32_t postLen = 0;
    memset(vis, 0, f->numBlocks);
    t2_dfs_rpo(f, 0u, vis, post, &postLen);

    for (uint32_t b = 0; b < f->numBlocks; b++) {
        T2Block *blk = &f->blocks[b];
        blk->reachable = vis[b];
        blk->idom = T2_NONE;
        blk->domChild = T2_NONE;
        blk->domSibling = T2_NONE;
        blk->loopHeader = T2_NONE;
        blk->loopDepth = 0u;
        blk->isLoopHeader = 0u;
        blk->rpoIdx = T2_NONE;
    }
    f->rpoCount = postLen;
    for (uint32_t i = 0; i < postLen; i++) {
        uint16_t b = post[postLen - 1u - i];
        f->rpoOrder[i] = b;
        f->blocks[b].rpoIdx = (uint16_t)i;
    }

    /* Prune unreachable predecessors from reachable blocks and their PHIs */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        T2Block *blk = &f->blocks[b];
        uint16_t wp = 0;
        for (uint16_t i = 0; i < blk->numPreds; i++) {
            if (f->blocks[blk->preds[i]].reachable) blk->preds[wp++] = blk->preds[i];
        }
        blk->numPreds = wp;
        for (uint16_t nid = blk->head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if (n->op != T2_PHI) break;
            uint16_t wi = 0;
            for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                uint16_t pb = (uint16_t)f->extraPool[n->extraOff + i];
                uint16_t pv = (uint16_t)f->extraPool[n->extraOff + i + 1u];
                if (f->blocks[pb].reachable) {
                    /* Verify pb is actually still a predecessor of b */
                    int found = 0;
                    for (uint16_t p = 0; p < blk->numPreds; p++) {
                        if (blk->preds[p] == pb) { found = 1; break; }
                    }
                    if (found) {
                        f->extraPool[n->extraOff + wi] = pb;
                        f->extraPool[n->extraOff + wi + 1u] = pv;
                        wi += 2u;
                    }
                }
            }
            n->extraLen = wi;
        }
    }

    /* Cooper-Harvey-Kennedy iterative dominators */
    f->blocks[0].idom = 0u;
    int changed = 1;
    while (changed) {
        changed = 0;
        for (uint32_t ri = 1u; ri < f->rpoCount; ri++) {
            uint16_t b = f->rpoOrder[ri];
            T2Block *blk = &f->blocks[b];
            uint16_t newIdom = T2_NONE;
            for (uint16_t i = 0; i < blk->numPreds; i++) {
                uint16_t p = blk->preds[i];
                if (f->blocks[p].idom != T2_NONE) {
                    newIdom = (newIdom == T2_NONE) ? p : t2_dom_intersect(f, p, newIdom);
                }
            }
            if (newIdom != T2_NONE && blk->idom != newIdom) {
                blk->idom = newIdom;
                changed = 1;
            }
        }
    }

    /* Build intrusive dominator tree child/sibling links */
    for (uint32_t ri = 1u; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        uint16_t parent = f->blocks[b].idom;
        if (parent != T2_NONE && parent != b) {
            f->blocks[b].domSibling = f->blocks[parent].domChild;
            f->blocks[parent].domChild = b;
        }
    }

    /* Natural loop detection: for each backedge u -> h where h dominates u */
    uint16_t wl[T2_MAX_BLOCKS];
    uint8_t inLoop[T2_MAX_BLOCKS];
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t u = f->rpoOrder[ri];
        T2Block *bu = &f->blocks[u];
        for (uint16_t si = 0; si < bu->numSuccs; si++) {
            uint16_t h = bu->succs[si];
            if (!t2_dominates(f, h, u)) continue;
            f->blocks[h].isLoopHeader = 1u;
            memset(inLoop, 0, f->numBlocks);
            inLoop[h] = 1u;
            uint32_t wlLen = 0;
            if (!inLoop[u]) { inLoop[u] = 1u; wl[wlLen++] = u; }
            while (wlLen > 0u) {
                uint16_t cur = wl[--wlLen];
                T2Block *bc = &f->blocks[cur];
                for (uint16_t pi = 0; pi < bc->numPreds; pi++) {
                    uint16_t p = bc->preds[pi];
                    if (!inLoop[p] && f->blocks[p].reachable) {
                        inLoop[p] = 1u;
                        wl[wlLen++] = p;
                    }
                }
            }
            for (uint32_t bi = 0; bi < f->numBlocks; bi++) {
                if (!inLoop[bi]) continue;
                f->blocks[bi].loopDepth++;
                /* Innermost loop header wins */
                if (f->blocks[bi].loopHeader == T2_NONE ||
                    f->blocks[h].rpoIdx > f->blocks[f->blocks[bi].loopHeader].rpoIdx) {
                    f->blocks[bi].loopHeader = h;
                }
            }
        }
    }
}

/* Split critical edges (from has >1 succ AND to has PHIs) so PHI edge moves are always trivial! */
static void t2_split_critical_edges(T2Func *f) {
    if (f->fail) return;
    uint32_t origBlocks = f->numBlocks;
    for (uint32_t bi = 0; bi < origBlocks && !f->fail; bi++) {
        T2Block *bt = &f->blocks[bi];
        if (!bt->reachable) continue;
        /* Check if bt actually has any live PHI nodes */
        int hasPhi = 0;
        for (uint16_t nid = bt->head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            if ((f->nodes[nid].flags & T2F_DEAD) != 0u) continue;
            if (f->nodes[nid].op == T2_PHI) { hasPhi = 1; break; }
            break;
        }
        if (!hasPhi) continue;

        for (uint16_t pi = 0; pi < bt->numPreds && !f->fail; pi++) {
            uint16_t pred = bt->preds[pi];
            T2Block *bp = &f->blocks[pred];
            if (bp->numSuccs <= 1u) continue;
            /* Split edge pred -> bi by inserting a new block mid */
            uint16_t mid = t2_new_block(f);
            if (f->fail) break;
            uint16_t jmp = t2_emit(f, mid, T2_JUMP, T2_TY_VOID, 0u, T2_NONE);
            f->nodes[jmp].imm0 = (uint16_t)bi;
            /* Redirect terminator target in pred from bi to mid */
            uint16_t tail = bp->tail;
            if (tail != T2_NONE) {
                T2Node *tn = &f->nodes[tail];
                if (tn->op == T2_BRANCH) {
                    if (tn->imm0 == bi) tn->imm0 = mid;
                    if (tn->imm1 == bi) tn->imm1 = mid;
                } else if (tn->op == T2_SWITCH_SHAPE) {
                    if (tn->imm0 == bi) tn->imm0 = mid;
                    for (uint32_t k = 0; k < tn->imm1; k++) {
                        if (f->extraPool[tn->extraOff + k * 3u + 2u] == bi) {
                            f->extraPool[tn->extraOff + k * 3u + 2u] = mid;
                        }
                    }
                } else if (tn->op == T2_SWITCH_INT) {
                    for (uint32_t k = 0; k < tn->extraLen; k++) {
                        if (f->extraPool[tn->extraOff + k] == bi) {
                            f->extraPool[tn->extraOff + k] = mid;
                        }
                    }
                }
            }
            /* Update PHI pred references in bi from pred to mid */
            for (uint16_t nid = bt->head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
                T2Node *pn = &f->nodes[nid];
                if (pn->op != T2_PHI) break;
                for (uint16_t k = 0; k < pn->extraLen; k += 2u) {
                    if (f->extraPool[pn->extraOff + k] == pred) {
                        f->extraPool[pn->extraOff + k] = mid;
                    }
                }
            }
        }
    }
    t2_analyze_cfg(f);
}

/* =========================================================================
 * Section 5: Algebraic Simplification, Box/Unbox Elimination & Const Folding
 * ========================================================================= */

static void t2_simplify(T2Func *f) {
    if (f->fail) return;
    uint16_t remap[T2_MAX_NODES];
    for (uint32_t pass = 0; pass < 3u && !f->fail; pass++) {
        int changed = 0;
        for (uint32_t i = 0; i < f->numNodes; i++) remap[i] = (uint16_t)i;

        for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
            uint16_t b = f->rpoOrder[ri];
            uint16_t nid = f->blocks[b].head;
            while (nid != T2_NONE) {
                uint16_t next = f->nodes[nid].nextInBlock;
                T2Node *n = &f->nodes[nid];
                if ((n->flags & T2F_DEAD) != 0u) { nid = next; continue; }

                /* Resolve inputs through current remap */
                for (int k = 0; k < 3; k++) {
                    if (n->in[k] != T2_NONE) {
                        uint16_t r = n->in[k];
                        while (remap[r] != r) r = remap[r];
                        n->in[k] = r;
                    }
                }
                if (n->op == T2_PHI) {
                    uint16_t same = T2_NONE;
                    int allSame = 1;
                    for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                        uint16_t v = (uint16_t)f->extraPool[n->extraOff + i + 1u];
                        while (remap[v] != v) v = remap[v];
                        f->extraPool[n->extraOff + i + 1u] = v;
                        if (v == nid) continue;
                        if (same == T2_NONE) same = v;
                        else if (same != v) allSame = 0;
                    }
                    if (allSame && same != T2_NONE) {
                        remap[nid] = same;
                        n->flags |= T2F_DEAD;
                        t2_unlink_node(f, nid);
                        changed = 1;
                    }
                    nid = next;
                    continue;
                }

                uint16_t a0 = n->in[0], a1 = n->in[1];
                T2Node *n0 = (a0 != T2_NONE) ? &f->nodes[a0] : NULL;
                T2Node *n1 = (a1 != T2_NONE) ? &f->nodes[a1] : NULL;

                /* Box/unbox & redundant conversion folding */
                if (n->op == T2_UNBOX_F64 && n0 != NULL) {
                    if (n0->op == T2_BOX_F64) {
                        remap[nid] = n0->in[0]; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->type == T2_TY_F64) {
                        remap[nid] = a0; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->op == T2_BOX_I32) {
                        n->op = T2_I32_TO_F64; n->in[0] = n0->in[0]; n->flags = 0u; n->frameState = T2_NONE; changed = 1;
                    } else if (n0->type == T2_TY_I32) {
                        n->op = T2_I32_TO_F64; n->flags = 0u; n->frameState = T2_NONE; changed = 1;
                    } else if (n0->op == T2_CONST_ANY && n0->imm64 < CH_FIRST_TAG_BITS) {
                        n->op = T2_CONST_F64; n->in[0] = T2_NONE; n->imm64 = n0->imm64; n->flags = 0u; n->frameState = T2_NONE; changed = 1;
                    }
                } else if (n->op == T2_F64_TO_I32 && n0 != NULL) {
                    if (n0->op == T2_I32_TO_F64) {
                        remap[nid] = n0->in[0]; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->op == T2_CONST_F64) {
                        double d = 0.0; memcpy(&d, &n0->imm64, 8);
                        n->op = T2_CONST_I32; n->in[0] = T2_NONE; n->imm0 = (uint32_t)ch_f64_to_i32(d);
                        n->flags = 0u; n->frameState = T2_NONE; changed = 1;
                    }
                } else if (n->op == T2_GUARD_OBJ && n0 != NULL) {
                    if (n0->op == T2_BOX_OBJ32) {
                        remap[nid] = n0->in[0]; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->type == T2_TY_OBJ32) {
                        remap[nid] = a0; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    }
                } else if (n->op == T2_BOX_F64 && n0 != NULL && n0->op == T2_CONST_F64) {
                    n->op = T2_CONST_ANY; n->in[0] = T2_NONE; n->imm64 = n0->imm64; changed = 1;
                } else if (n->op == T2_BOX_I32 && n0 != NULL && n0->op == T2_CONST_I32) {
                    double d = (double)(int32_t)n0->imm0;
                    n->op = T2_CONST_ANY; n->in[0] = T2_NONE; memcpy(&n->imm64, &d, 8); changed = 1;
                } else if (n->op == T2_BOX_BOOL && n0 != NULL && n0->op == T2_CONST_BOOL) {
                    n->op = T2_CONST_ANY; n->in[0] = T2_NONE;
                    n->imm64 = n0->imm0 ? CH_ETAG_TRUE : CH_ETAG_FALSE; changed = 1;
                } else if (n->op == T2_TO_BOOL && n0 != NULL) {
                    if (n0->op == T2_BOX_BOOL) {
                        remap[nid] = n0->in[0]; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->type == T2_TY_BOOL) {
                        remap[nid] = a0; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    } else if (n0->type == T2_TY_OBJ32 || n0->op == T2_BOX_OBJ32) {
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = 1u; changed = 1;
                    } else if (n0->op == T2_CONST_ANY &&
                               (n0->imm64 == CH_ETAG_NULL || n0->imm64 == CH_ETAG_UNDEFINED || n0->imm64 == CH_ETAG_FALSE)) {
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = 0u; changed = 1;
                    } else if (n0->op == T2_CONST_ANY && n0->imm64 == CH_ETAG_TRUE) {
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = 1u; changed = 1;
                    }
                } else if (n->op == T2_NOT_BOOL && n0 != NULL) {
                    if (n0->op == T2_CONST_BOOL) {
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = n0->imm0 ^ 1u; changed = 1;
                    } else if (n0->op == T2_NOT_BOOL) {
                        remap[nid] = n0->in[0]; n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                    }
                } else if (n->op == T2_IS_NULLISH && n0 != NULL) {
                    if (n0->type == T2_TY_OBJ32 || n0->op == T2_BOX_OBJ32) {
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = n->imm0 ? 1u : 0u; changed = 1;
                    } else if (n0->op == T2_CONST_ANY) {
                        int isN = (n0->imm64 == CH_ETAG_NULL || n0->imm64 == CH_ETAG_UNDEFINED);
                        n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = (uint32_t)(n->imm0 ? !isN : isN); changed = 1;
                    }
                } else if (n->op == T2_GUARD_NOT_FROZEN && n0 != NULL && n0->op == T2_NEW_OBJ) {
                    n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                } else if (n->op == T2_GUARD_INLINE_CAP && n0 != NULL && n0->op == T2_NEW_OBJ && n0->imm0 >= n->imm0) {
                    n->flags |= T2F_DEAD; t2_unlink_node(f, nid); changed = 1;
                } else if ((n->op == T2_FADD || n->op == T2_FSUB || n->op == T2_FMUL || n->op == T2_FDIV) &&
                           n0 != NULL && n1 != NULL && n0->op == T2_CONST_F64 && n1->op == T2_CONST_F64) {
                    double d0 = 0.0, d1 = 0.0;
                    memcpy(&d0, &n0->imm64, 8); memcpy(&d1, &n1->imm64, 8);
                    double r = (n->op == T2_FADD) ? (d0 + d1)
                             : (n->op == T2_FSUB) ? (d0 - d1)
                             : (n->op == T2_FMUL) ? (d0 * d1) : (d0 / d1);
                    n->op = T2_CONST_F64; n->in[0] = n->in[1] = T2_NONE;
                    n->imm64 = ch_box_arith_result(r); changed = 1;
                } else if ((n->op == T2_BIT_AND || n->op == T2_BIT_OR || n->op == T2_BIT_XOR) &&
                           n0 != NULL && n1 != NULL && n0->op == T2_CONST_I32 && n1->op == T2_CONST_I32) {
                    uint32_t r = (n->op == T2_BIT_AND) ? (n0->imm0 & n1->imm0)
                               : (n->op == T2_BIT_OR)  ? (n0->imm0 | n1->imm0) : (n0->imm0 ^ n1->imm0);
                    n->op = T2_CONST_I32; n->in[0] = n->in[1] = T2_NONE; n->imm0 = r; changed = 1;
                } else if ((n->op == T2_GENERIC_CMP || n->op == T2_ANY_STRICT_EQ) && n0 != NULL && n1 != NULL) {
                    uint32_t cmpOp = (n->op == T2_ANY_STRICT_EQ)
                        ? (n->imm0 ? CH_OP_STRICT_NEQ : CH_OP_STRICT_EQ)
                        : n->imm0;
                    if (n0->op == T2_BOX_F64 && n1->op == T2_BOX_F64) {
                        n->op = T2_FCMP; n->in[0] = n0->in[0]; n->in[1] = n1->in[0];
                        n->imm0 = cmpOp; n->flags = 0u; changed = 1;
                    } else if (n0->op == T2_BOX_F64 && n1->op == T2_CONST_ANY && n1->imm64 < CH_FIRST_TAG_BITS) {
                        uint16_t cf = t2_alloc_node(f, T2_CONST_F64, T2_TY_F64, 0u, T2_NONE);
                        if (!f->fail && cf < T2_MAX_NODES) {
                            remap[cf] = cf;
                            f->nodes[cf].imm64 = n1->imm64;
                            t2_insert_before(f, b, nid, cf);
                            n->op = T2_FCMP; n->in[0] = n0->in[0]; n->in[1] = cf;
                            n->imm0 = cmpOp; n->flags = 0u; changed = 1;
                        }
                    } else if (n1->op == T2_BOX_F64 && n0->op == T2_CONST_ANY && n0->imm64 < CH_FIRST_TAG_BITS) {
                        uint16_t cf = t2_alloc_node(f, T2_CONST_F64, T2_TY_F64, 0u, T2_NONE);
                        if (!f->fail && cf < T2_MAX_NODES) {
                            remap[cf] = cf;
                            f->nodes[cf].imm64 = n0->imm64;
                            t2_insert_before(f, b, nid, cf);
                            n->op = T2_FCMP; n->in[0] = cf; n->in[1] = n1->in[0];
                            n->imm0 = cmpOp; n->flags = 0u; changed = 1;
                        }
                    } else if (n0->op == T2_BOX_OBJ32 && n1->op == T2_BOX_OBJ32 &&
                               (cmpOp == CH_OP_EQ || cmpOp == CH_OP_NEQ ||
                                cmpOp == CH_OP_STRICT_EQ || cmpOp == CH_OP_STRICT_NEQ)) {
                        n->op = T2_OCMP; n->in[0] = n0->in[0]; n->in[1] = n1->in[0];
                        n->imm0 = cmpOp; n->flags = 0u; changed = 1;
                    }
                } else if (n->op == T2_BRANCH && n0 != NULL && n0->op == T2_CONST_BOOL) {
                    uint32_t tgt = n0->imm0 ? n->imm0 : n->imm1;
                    n->op = T2_JUMP; n->in[0] = T2_NONE; n->imm0 = tgt; n->imm1 = 0u;
                    changed = 1;
                }
                nid = next;
            }
        }
        if (!changed) break;
        /* Flatten transitive remaps */
        for (uint32_t i = 0; i < f->numNodes; i++) {
            uint16_t r = remap[i];
            while (remap[r] != r) r = remap[r];
            remap[i] = r;
        }
        t2_remap_all_refs(f, remap);
        t2_analyze_cfg(f);
    }
}

/* =========================================================================
 * Section 6: Escape Analysis & Scalar Replacement of Aggregates (SRA)
 * ========================================================================= */

#define T2_SRA_MAX_CANDS 32u

typedef struct {
    uint16_t allocId;
    uint16_t inlineCap;
    uint16_t protoNodeId;
    uint32_t constProtoOff;
    uint32_t initShape;
    uint8_t  escaped;
} T2SraCand;

typedef struct {
    uint8_t  valid;
    uint32_t shapeId;
    uint16_t numSlots;
    uint16_t slots[T2_MAX_VOBJ_SLOTS];
} T2SraObjState;

static void t2_escape_and_sra(T2Func *f) {
    if (f->fail) return;
    T2SraCand cands[T2_SRA_MAX_CANDS];
    uint32_t nCands = 0;
    int8_t nodeToCand[T2_MAX_NODES];
    memset(nodeToCand, -1, (size_t)f->numNodes);

    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            if (n->op == T2_NEW_OBJ && n->imm0 <= T2_MAX_VOBJ_SLOTS && nCands < T2_SRA_MAX_CANDS) {
                uint32_t ci = nCands++;
                cands[ci].allocId = nid;
                cands[ci].inlineCap = (uint16_t)n->imm0;
                cands[ci].protoNodeId = n->in[0];
                cands[ci].constProtoOff = (uint32_t)n->imm64;
                cands[ci].initShape = n->imm1;
                cands[ci].escaped = 0u;
                nodeToCand[nid] = (int8_t)ci;
            }
        }
    }
    if (nCands == 0u) return;

    /* Map T2_BOX_OBJ32(alloc) -> same candidate so non-escaping boxed checks don't force escape */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            if (n->op == T2_BOX_OBJ32 && n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                nodeToCand[nid] = nodeToCand[n->in[0]];
            }
        }
    }

    /* Pass 1: Escape detection over all reachable IR nodes (fixed point for nested virtual objects) */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            uint16_t op = n->op;
            if (op == T2_BOX_OBJ32) continue;
            if (op == T2_LOAD_SLOT && n->imm0 < T2_MAX_VOBJ_SLOTS) continue;
            if (op == T2_STORE_SLOT || op == T2_STORE_SLOT_ADD) {
                /* Receiver in[0] does not escape if slot < cap; value in[1] escapes unless receiver is also a cand! */
                int8_t rc = (n->in[0] != T2_NONE) ? nodeToCand[n->in[0]] : -1;
                if (rc >= 0 && n->imm0 >= cands[rc].inlineCap) cands[rc].escaped = 1u;
                if (n->in[1] != T2_NONE && nodeToCand[n->in[1]] >= 0 && rc < 0) {
                    cands[nodeToCand[n->in[1]]].escaped = 1u;
                }
                continue;
            }
            if (op == T2_GUARD_SHAPE || op == T2_GUARD_SHAPE_SET || op == T2_GUARD_PROTO ||
                op == T2_GUARD_NOT_FROZEN || op == T2_GUARD_INLINE_CAP || op == T2_GUARD_OBJ ||
                op == T2_TO_BOOL || op == T2_IS_NULLISH) {
                continue;
            }
            /* Any other use (PHI, RETURN, THROW, CALL, GENERIC, OCMP, SWITCH_SHAPE, etc.) escapes! */
            for (int k = 0; k < 3; k++) {
                if (n->in[k] != T2_NONE && nodeToCand[n->in[k]] >= 0) {
                    cands[nodeToCand[n->in[k]]].escaped = 1u;
                }
            }
            if (op == T2_PHI) {
                for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                    uint16_t v = (uint16_t)f->extraPool[n->extraOff + i + 1u];
                    if (v != T2_NONE && nodeToCand[v] >= 0) cands[nodeToCand[v]].escaped = 1u;
                }
            } else if (op == T2_CALL || op == T2_CALL_METHOD || op == T2_CONSTRUCT) {
                for (uint16_t i = 0; i < n->extraLen; i++) {
                    uint16_t v = (uint16_t)f->extraPool[n->extraOff + i];
                    if (v != T2_NONE && nodeToCand[v] >= 0) cands[nodeToCand[v]].escaped = 1u;
                }
            }
        }
    }
    /* Propagate escape across nested virtual object stores (if container escapes, stored child escapes!) */
    int escChanged = 1;
    while (escChanged) {
        escChanged = 0;
        for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
            uint16_t b = f->rpoOrder[ri];
            for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
                T2Node *n = &f->nodes[nid];
                if ((n->flags & T2F_DEAD) != 0u) continue;
                if (n->op == T2_STORE_SLOT || n->op == T2_STORE_SLOT_ADD) {
                    int8_t rc = (n->in[0] != T2_NONE) ? nodeToCand[n->in[0]] : -1;
                    int8_t vc = (n->in[1] != T2_NONE) ? nodeToCand[n->in[1]] : -1;
                    if (rc >= 0 && vc >= 0 && cands[rc].escaped && !cands[vc].escaped) {
                        cands[vc].escaped = 1u;
                        escChanged = 1;
                    }
                }
            }
        }
    }

    /* Check if any non-escaping candidate remains */
    uint32_t liveCands = 0;
    for (uint32_t ci = 0; ci < nCands; ci++) {
        if (!cands[ci].escaped) liveCands++;
    }
    if (liveCands == 0u) return;

    /* Find a constant undefined node in block 0 (for uninitialized slots) */
    uint16_t undefNode = T2_NONE;
    for (uint16_t nid = f->blocks[0].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
        if (f->nodes[nid].op == T2_CONST_ANY && f->nodes[nid].imm64 == CH_ETAG_UNDEFINED) {
            undefNode = nid; break;
        }
    }
    if (undefNode == T2_NONE) {
        undefNode = t2_alloc_node(f, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
        if (f->fail) return;
        f->nodes[undefNode].imm64 = CH_ETAG_UNDEFINED;
        t2_prepend_node(f, 0u, undefNode);
    }

    /* Pass 2: Verify single-valued forward state across CFG (mark escaping on any merge conflict or mismatch) */
    T2SraObjState *blkOut = (T2SraObjState *)calloc((size_t)f->numBlocks * nCands, sizeof(T2SraObjState));
    if (!blkOut) return;

    for (int attempt = 0; attempt < 2; attempt++) {
        int conflictFound = 0;
        memset(blkOut, 0, (size_t)f->numBlocks * nCands * sizeof(T2SraObjState));
        for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
            uint16_t b = f->rpoOrder[ri];
            T2Block *blk = &f->blocks[b];
            T2SraObjState cur[T2_SRA_MAX_CANDS];
            memset(cur, 0, (size_t)nCands * sizeof(T2SraObjState));

            for (uint32_t ci = 0; ci < nCands; ci++) {
                if (cands[ci].escaped) continue;
                if (blk->numPreds == 0u) continue;
                /* If block is a loop header and alloc dominates it, require no mutation inside loop */
                int anyValid = 0, conflict = 0;
                for (uint16_t pi = 0; pi < blk->numPreds; pi++) {
                    uint16_t p = blk->preds[pi];
                    if (f->blocks[p].rpoIdx >= blk->rpoIdx) {
                        /* Backedge: if alloc created outside this loop, conservatively mark escaping */
                        uint16_t ab = f->nodes[cands[ci].allocId].block;
                        if (ab != T2_NONE && f->blocks[ab].rpoIdx < blk->rpoIdx) {
                            conflict = 1; break;
                        }
                        continue;
                    }
                    const T2SraObjState *ps = &blkOut[(size_t)p * nCands + ci];
                    if (!ps->valid) {
                        if (anyValid) { conflict = 1; break; }
                    } else if (!anyValid) {
                        cur[ci] = *ps;
                        anyValid = 1;
                    } else {
                        if (cur[ci].shapeId != ps->shapeId || cur[ci].numSlots != ps->numSlots) {
                            conflict = 1; break;
                        }
                        for (uint16_t s = 0; s < cur[ci].numSlots; s++) {
                            if (cur[ci].slots[s] != ps->slots[s]) { conflict = 1; break; }
                        }
                        if (conflict) break;
                    }
                }
                if (conflict) {
                    cands[ci].escaped = 1u;
                    conflictFound = 1;
                }
            }

            /* Walk instructions in block b */
            for (uint16_t nid = blk->head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
                T2Node *n = &f->nodes[nid];
                if ((n->flags & T2F_DEAD) != 0u) continue;
                if (n->op == T2_NEW_OBJ && nodeToCand[nid] >= 0) {
                    int8_t ci = nodeToCand[nid];
                    if (!cands[ci].escaped) {
                        cur[ci].valid = 1u;
                        cur[ci].shapeId = cands[ci].initShape;
                        cur[ci].numSlots = 0u;
                        for (uint16_t s = 0; s < T2_MAX_VOBJ_SLOTS; s++) cur[ci].slots[s] = undefNode;
                    }
                } else if ((n->op == T2_STORE_SLOT || n->op == T2_STORE_SLOT_ADD) &&
                           n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                    int8_t ci = nodeToCand[n->in[0]];
                    if (!cands[ci].escaped) {
                        if (!cur[ci].valid || n->imm0 >= cands[ci].inlineCap) {
                            cands[ci].escaped = 1u; conflictFound = 1;
                        } else {
                            cur[ci].slots[n->imm0] = n->in[1];
                            if (n->imm0 + 1u > cur[ci].numSlots) cur[ci].numSlots = (uint16_t)(n->imm0 + 1u);
                            if (n->op == T2_STORE_SLOT_ADD) cur[ci].shapeId = n->imm1;
                        }
                    }
                } else if (n->op == T2_LOAD_SLOT && n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                    int8_t ci = nodeToCand[n->in[0]];
                    if (!cands[ci].escaped && (!cur[ci].valid || n->imm0 >= cands[ci].inlineCap)) {
                        cands[ci].escaped = 1u; conflictFound = 1;
                    }
                } else if (n->op == T2_GUARD_SHAPE && n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                    int8_t ci = nodeToCand[n->in[0]];
                    if (!cands[ci].escaped && (!cur[ci].valid || cur[ci].shapeId != n->imm0)) {
                        cands[ci].escaped = 1u; conflictFound = 1;
                    }
                } else if (n->op == T2_GUARD_SHAPE_SET && n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                    int8_t ci = nodeToCand[n->in[0]];
                    if (!cands[ci].escaped) {
                        uint32_t s2 = (uint32_t)n->imm64, s3 = (uint32_t)(n->imm64 >> 32);
                        int match = cur[ci].valid && (cur[ci].shapeId == n->imm0 || cur[ci].shapeId == n->imm1 ||
                                    (s2 != 0u && cur[ci].shapeId == s2) || (s3 != 0u && cur[ci].shapeId == s3));
                        if (!match) { cands[ci].escaped = 1u; conflictFound = 1; }
                    }
                } else if (n->op == T2_GUARD_PROTO && n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0) {
                    int8_t ci = nodeToCand[n->in[0]];
                    uint32_t effProto = (cands[ci].constProtoOff != 0u) ? cands[ci].constProtoOff
                                      : (cands[ci].protoNodeId == T2_NONE ? f->vm->objectProto : 0u);
                    if (!cands[ci].escaped && (!cur[ci].valid || effProto == 0u || effProto != n->imm0)) {
                        cands[ci].escaped = 1u; conflictFound = 1;
                    }
                }
            }
            memcpy(&blkOut[(size_t)b * nCands], cur, (size_t)nCands * sizeof(T2SraObjState));
        }
        if (!conflictFound) break;
    }

    /* Pass 3: Rewrite IR for all surviving non-escaping candidates + attach T2FsVObj to FrameStates! */
    liveCands = 0;
    for (uint32_t ci = 0; ci < nCands; ci++) {
        if (!cands[ci].escaped) liveCands++;
    }
    if (liveCands == 0u) { free(blkOut); return; }

    uint16_t remap[T2_MAX_NODES];
    for (uint32_t i = 0; i < f->numNodes; i++) remap[i] = (uint16_t)i;
    uint8_t fsSnapshotted[T2_MAX_FS];
    memset(fsSnapshotted, 0, f->numFrameStates);

    memset(blkOut, 0, (size_t)f->numBlocks * nCands * sizeof(T2SraObjState));
    for (uint32_t ri = 0; ri < f->rpoCount && !f->fail; ri++) {
        uint16_t b = f->rpoOrder[ri];
        T2Block *blk = &f->blocks[b];
        T2SraObjState cur[T2_SRA_MAX_CANDS];
        memset(cur, 0, (size_t)nCands * sizeof(T2SraObjState));

        for (uint32_t ci = 0; ci < nCands; ci++) {
            if (cands[ci].escaped) continue;
            for (uint16_t pi = 0; pi < blk->numPreds; pi++) {
                uint16_t p = blk->preds[pi];
                if (f->blocks[p].rpoIdx < blk->rpoIdx && blkOut[(size_t)p * nCands + ci].valid) {
                    cur[ci] = blkOut[(size_t)p * nCands + ci];
                    break;
                }
            }
        }

        uint16_t nid = blk->head;
        while (nid != T2_NONE && !f->fail) {
            uint16_t next = f->nodes[nid].nextInBlock;
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) { nid = next; continue; }

            /* Snapshot any live virtual objects referenced by this deopt point's FrameState chain! */
            if ((n->flags & T2F_DEOPT) != 0u && n->frameState != T2_NONE && !fsSnapshotted[n->frameState]) {
                fsSnapshotted[n->frameState] = 1u;
                uint32_t candMask = 0u;
                for (uint16_t fsi = n->frameState; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
                    const T2FrameState *fs = &f->frameStates[fsi];
                    if (fs->thisValNode != T2_NONE && nodeToCand[fs->thisValNode] >= 0 && !cands[nodeToCand[fs->thisValNode]].escaped)
                        candMask |= (1u << nodeToCand[fs->thisValNode]);
                    for (uint8_t k = 0; k < fs->numLiveRegs; k++) {
                        uint16_t rn = f->fsRegs[fs->liveOff + k].nodeId;
                        if (rn != T2_NONE && nodeToCand[rn] >= 0 && !cands[nodeToCand[rn]].escaped)
                            candMask |= (1u << nodeToCand[rn]);
                    }
                }
                /* Transitively include nested virtual objects referenced by slots of captured vobjs */
                int mChg = 1;
                while (mChg) {
                    mChg = 0;
                    for (uint32_t ci = 0; ci < nCands; ci++) {
                        if (((candMask >> ci) & 1u) == 0u || !cur[ci].valid) continue;
                        for (uint16_t s = 0; s < cur[ci].numSlots; s++) {
                            uint16_t sv = cur[ci].slots[s];
                            if (sv != T2_NONE && nodeToCand[sv] >= 0 && !cands[nodeToCand[sv]].escaped) {
                                uint32_t bit = 1u << nodeToCand[sv];
                                if ((candMask & bit) == 0u) { candMask |= bit; mChg = 1; }
                            }
                        }
                    }
                }
                if (candMask != 0u) {
                    T2FrameState *tfs = &f->frameStates[n->frameState];
                    tfs->vobjOff = f->numFsVObjs;
                    uint16_t vc = 0;
                    for (uint32_t ci = 0; ci < nCands; ci++) {
                        if (((candMask >> ci) & 1u) == 0u || !cur[ci].valid) continue;
                        if (f->numFsVObjs >= T2_MAX_FS_VOBJS) { f->fail = 1; break; }
                        T2FsVObj *vo = &f->fsVObjs[f->numFsVObjs++];
                        vo->vobjNodeId = cands[ci].allocId;
                        vo->protoNodeId = cands[ci].protoNodeId;
                        vo->constProtoOff = cands[ci].constProtoOff;
                        vo->shapeId = cur[ci].shapeId;
                        vo->inlineCap = cands[ci].inlineCap;
                        vo->numSlots = cur[ci].numSlots;
                        for (uint16_t s = 0; s < cur[ci].numSlots; s++) {
                            uint16_t sv = cur[ci].slots[s];
                            while (remap[sv] != sv) sv = remap[sv];
                            vo->slotNodes[s] = sv;
                        }
                        vc++;
                    }
                    tfs->numVObjs = vc;
                }
            }

            if (n->op == T2_NEW_OBJ && nodeToCand[nid] >= 0 && !cands[nodeToCand[nid]].escaped) {
                int8_t ci = nodeToCand[nid];
                cur[ci].valid = 1u;
                cur[ci].shapeId = cands[ci].initShape;
                cur[ci].numSlots = 0u;
                for (uint16_t s = 0; s < T2_MAX_VOBJ_SLOTS; s++) cur[ci].slots[s] = undefNode;
                /* Mark virtual object: emits ZERO instructions! */
                n->type = T2_TY_VOBJ;
                n->flags = 0u;
            } else if (n->op == T2_BOX_OBJ32 && n->in[0] != T2_NONE &&
                       nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                remap[nid] = cands[nodeToCand[n->in[0]]].allocId;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else if ((n->op == T2_STORE_SLOT || n->op == T2_STORE_SLOT_ADD) &&
                       n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                int8_t ci = nodeToCand[n->in[0]];
                uint16_t val = n->in[1];
                while (remap[val] != val) val = remap[val];
                cur[ci].slots[n->imm0] = val;
                if (n->imm0 + 1u > cur[ci].numSlots) cur[ci].numSlots = (uint16_t)(n->imm0 + 1u);
                if (n->op == T2_STORE_SLOT_ADD) cur[ci].shapeId = n->imm1;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else if (n->op == T2_LOAD_SLOT && n->in[0] != T2_NONE &&
                       nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                int8_t ci = nodeToCand[n->in[0]];
                uint16_t sv = cur[ci].slots[n->imm0];
                while (remap[sv] != sv) sv = remap[sv];
                /* LOAD_SLOT had type ANY; if scalar value is F64/I32/BOOL/OBJ32, keep it unboxed
                 * if consumers accept it (we insert a BOX only if needed, then simplify removes BOX(UNBOX)!) */
                if (f->nodes[sv].type == T2_TY_ANY || f->nodes[sv].type == T2_TY_VOBJ) {
                    remap[nid] = sv;
                    n->flags |= T2F_DEAD;
                    t2_unlink_node(f, nid);
                } else {
                    uint8_t sty = f->nodes[sv].type;
                    n->op = (sty == T2_TY_F64) ? T2_BOX_F64
                          : (sty == T2_TY_I32) ? T2_BOX_I32
                          : (sty == T2_TY_BOOL) ? T2_BOX_BOOL : T2_BOX_OBJ32;
                    n->in[0] = sv;
                    n->in[1] = n->in[2] = T2_NONE;
                    n->imm0 = n->imm1 = 0u;
                    n->flags = 0u;
                }
            } else if ((n->op == T2_GUARD_SHAPE || n->op == T2_GUARD_SHAPE_SET ||
                        n->op == T2_GUARD_PROTO || n->op == T2_GUARD_NOT_FROZEN ||
                        n->op == T2_GUARD_INLINE_CAP || n->op == T2_GUARD_OBJ) &&
                       n->in[0] != T2_NONE && nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                if (n->op == T2_GUARD_OBJ) remap[nid] = cands[nodeToCand[n->in[0]]].allocId;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else if (n->op == T2_TO_BOOL && n->in[0] != T2_NONE &&
                       nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = 1u; n->flags = 0u;
            } else if (n->op == T2_IS_NULLISH && n->in[0] != T2_NONE &&
                       nodeToCand[n->in[0]] >= 0 && !cands[nodeToCand[n->in[0]]].escaped) {
                n->op = T2_CONST_BOOL; n->in[0] = T2_NONE; n->imm0 = n->imm0 ? 1u : 0u; n->flags = 0u;
            }
            nid = next;
        }
        memcpy(&blkOut[(size_t)b * nCands], cur, (size_t)nCands * sizeof(T2SraObjState));
    }

    for (uint32_t i = 0; i < f->numNodes; i++) {
        uint16_t r = remap[i];
        while (remap[r] != r) r = remap[r];
        remap[i] = r;
    }
    t2_remap_all_refs(f, remap);
    free(blkOut);
}

/* =========================================================================
 * Section 7: Dominator-Tree GVN, Guard Elim, Load-Store Forwarding, LICM, DCE
 * ========================================================================= */

#define T2_GVN_MAX_ENTRIES 1024u

#define T2_EFF_MEM   0x01u
#define T2_EFF_SHAPE 0x02u
#define T2_EFF_GC    0x04u
#define T2_EFF_GLOB  0x08u

typedef struct {
    uint16_t op;
    uint16_t in0;
    uint16_t in1;
    uint32_t imm0;
    uint32_t imm1;
    uint32_t memEpoch;
    uint64_t imm64;
    uint16_t valId;
} T2GvnEntry;

typedef struct {
    uint16_t objId;
    uint16_t slot;
    uint32_t atom;
    uint16_t valId;
    uint32_t validEpoch;
} T2FieldEntry;

typedef struct {
    T2Func      *f;
    uint16_t    *remap;
    T2GvnEntry   gvn[T2_GVN_MAX_ENTRIES];
    uint32_t     gvnLen;
    T2FieldEntry fields[1024];
    uint32_t     fieldsLen;
    uint32_t     memEpoch;
    uint32_t     shapeEpoch;
    uint32_t     gcEpoch;
    uint32_t     globEpoch;
    uint32_t     nextEpoch;
    uint32_t     epochGuardGc; /* gcEpoch at which T2_GUARD_EPOCH was last verified */
    uint8_t      blkEff[T2_MAX_BLOCKS];
    uint32_t     visitStamp[T2_MAX_BLOCKS];
    uint32_t     curStamp;
    uint32_t     globAtoms[64];
    uint32_t     numGlobAtoms;
    uint8_t      globAtomsOverflow;
} T2GvnCtx;

static int t2_atom_in_glob_reads(const T2GvnCtx *g, uint32_t atom) {
    if (atom == 0u || g->globAtomsOverflow) return 1;
    for (uint32_t i = 0; i < g->numGlobAtoms; i++) {
        if (g->globAtoms[i] == atom) return 1;
    }
    return 0;
}

static uint8_t t2_node_effects(const T2Func *f, const T2GvnCtx *g, const T2Node *n) {
    uint16_t op = n->op;
    if (op == T2_STORE_SLOT) {
        uint8_t eff = T2_EFF_MEM;
        uint8_t vty = (n->in[1] != T2_NONE) ? f->nodes[n->in[1]].type : T2_TY_ANY;
        if (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32) eff |= T2_EFF_GC;
        if (t2_atom_in_glob_reads(g, (uint32_t)n->imm64)) eff |= T2_EFF_GLOB;
        return eff;
    }
    if (op == T2_STORE_SLOT_ADD) {
        uint8_t eff = T2_EFF_MEM | T2_EFF_SHAPE | T2_EFF_GLOB;
        uint8_t vty = (n->in[1] != T2_NONE) ? f->nodes[n->in[1]].type : T2_TY_ANY;
        if (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32) eff |= T2_EFF_GC;
        return eff;
    }
    if (op == T2_NEW_OBJ || op == T2_NEW_ARRAY || op == T2_NEW_CLOSURE ||
        op == T2_NEW_CELL || op == T2_NEW_OBJ_BUF || op == T2_NEW_ARR_BUF ||
        op == T2_LOAD_STR || op == T2_TYPEOF || op == T2_THIS) {
        return ((n->flags & T2F_SAFEPOINT) != 0u) ? T2_EFF_GC : 0u;
    }
    if (op == T2_STORE_CELL || op == T2_SET_CL_UPVAL || op == T2_ARRAY_PUSH) {
        return T2_EFF_MEM | T2_EFF_GC;
    }
    if (op == T2_ANY_STRICT_EQ) {
        return T2_EFF_GC; /* string comparison never mutates shapes/globals/slots, may not GC but conservative */
    }
    if ((n->flags & T2F_SIDE_EFF) != 0u || op == T2_CALL || op == T2_CALL_METHOD || op == T2_CONSTRUCT) {
        return T2_EFF_MEM | T2_EFF_SHAPE | T2_EFF_GC | T2_EFF_GLOB;
    }
    if ((n->flags & T2F_SAFEPOINT) != 0u) {
        return T2_EFF_GC;
    }
    return 0u;
}

static uint8_t t2_path_effects_from_idom(T2GvnCtx *g, uint16_t b) {
    const T2Func *f = g->f;
    uint16_t dom = f->blocks[b].idom;
    if (dom == T2_NONE || b == 0u) return T2_EFF_MEM | T2_EFF_SHAPE | T2_EFF_GC | T2_EFF_GLOB;
    uint32_t stamp = ++g->curStamp;
    uint16_t work[T2_MAX_BLOCKS];
    uint32_t wLen = 0;
    uint8_t eff = 0u;
    g->visitStamp[dom] = stamp;
    if (f->blocks[b].isLoopHeader) {
        eff |= g->blkEff[b];
        g->visitStamp[b] = stamp;
    }
    for (uint16_t pi = 0; pi < f->blocks[b].numPreds; pi++) {
        uint16_t p = f->blocks[b].preds[pi];
        if (p < f->numBlocks && f->blocks[p].rpoIdx < f->rpoCount &&
            g->visitStamp[p] != stamp && t2_dominates(f, dom, p)) {
            g->visitStamp[p] = stamp;
            work[wLen++] = p;
        }
    }
    while (wLen > 0u) {
        uint16_t cur = work[--wLen];
        eff |= g->blkEff[cur];
        if (eff == (T2_EFF_MEM | T2_EFF_SHAPE | T2_EFF_GC | T2_EFF_GLOB)) break;
        for (uint16_t pi = 0; pi < f->blocks[cur].numPreds; pi++) {
            uint16_t p = f->blocks[cur].preds[pi];
            if (p < f->numBlocks && f->blocks[p].rpoIdx < f->rpoCount &&
                g->visitStamp[p] != stamp && t2_dominates(f, dom, p)) {
                g->visitStamp[p] = stamp;
                work[wLen++] = p;
            }
        }
    }
    return eff;
}

static inline uint16_t gvn_resolve(const T2GvnCtx *g, uint16_t v) {
    if (v == T2_NONE) return T2_NONE;
    while (g->remap[v] != v) v = g->remap[v];
    return v;
}

static uint16_t gvn_find(const T2GvnCtx *g, uint16_t op, uint16_t in0, uint16_t in1,
                         uint32_t imm0, uint32_t imm1, uint64_t imm64, uint32_t memEp) {
    for (int32_t i = (int32_t)g->gvnLen - 1; i >= 0; i--) {
        const T2GvnEntry *e = &g->gvn[i];
        if (e->op == op && e->in0 == in0 && e->in1 == in1 &&
            e->imm0 == imm0 && e->imm1 == imm1 && e->imm64 == imm64 && e->memEpoch == memEp) {
            return e->valId;
        }
    }
    return T2_NONE;
}

static void gvn_push(T2GvnCtx *g, uint16_t op, uint16_t in0, uint16_t in1,
                     uint32_t imm0, uint32_t imm1, uint64_t imm64, uint32_t memEp, uint16_t valId) {
    if (g->gvnLen >= T2_GVN_MAX_ENTRIES) return;
    g->gvn[g->gvnLen++] = (T2GvnEntry){ op, in0, in1, imm0, imm1, memEp, imm64, valId };
}

static inline int t2_const_any_is_prim(uint64_t v) {
    return (v < CH_FIRST_TAG_BITS) || v == CH_ETAG_UNDEFINED || v == CH_ETAG_NULL ||
           v == CH_ETAG_FALSE || v == CH_ETAG_TRUE;
}

static void t2_gvn_dfs(T2GvnCtx *g, uint16_t b) {
    T2Func *f = g->f;
    uint32_t savedGvn = g->gvnLen;
    uint32_t savedFields = g->fieldsLen;
    uint32_t savedMem = g->memEpoch;
    uint32_t savedShape = g->shapeEpoch;
    uint32_t savedGc = g->gcEpoch;
    uint32_t savedGlob = g->globEpoch;
    uint32_t savedEpGuard = g->epochGuardGc;

    /* At merge blocks / loop headers, bump only the specific effect epochs actually mutated
     * on paths from idom(b) to b (and across loop body for loop headers). */
    if (b != 0u && (f->blocks[b].numPreds > 1u || f->blocks[b].isLoopHeader)) {
        uint8_t eff = t2_path_effects_from_idom(g, b);
        if ((eff & T2_EFF_MEM) != 0u)   g->memEpoch   = ++g->nextEpoch;
        if ((eff & T2_EFF_SHAPE) != 0u) g->shapeEpoch = ++g->nextEpoch;
        if ((eff & T2_EFF_GC) != 0u)    g->gcEpoch    = ++g->nextEpoch;
        if ((eff & (T2_EFF_GLOB | T2_EFF_GC)) != 0u) g->globEpoch = ++g->nextEpoch;
    }

    /* Narrowing from dominating T2_SWITCH_SHAPE: if block b's sole predecessor ends in
     * T2_SWITCH_SHAPE(obj) matching (caseShape, caseProto) -> b, record those guards immediately! */
    if (b != 0u && f->blocks[b].numPreds == 1u) {
        uint16_t p = f->blocks[b].preds[0];
        uint16_t pt = f->blocks[p].tail;
        if (pt != T2_NONE && f->nodes[pt].op == T2_SWITCH_SHAPE) {
            const T2Node *sw = &f->nodes[pt];
            uint16_t obj = gvn_resolve(g, sw->in[0]);
            uint32_t nCases = sw->imm1;
            int matchCnt = 0;
            uint32_t mShape = 0u, mProto = 0u;
            for (uint32_t k = 0; k < nCases; k++) {
                if (f->extraPool[sw->extraOff + k * 3u + 2u] == b) {
                    mShape = f->extraPool[sw->extraOff + k * 3u];
                    mProto = f->extraPool[sw->extraOff + k * 3u + 1u];
                    matchCnt++;
                }
            }
            if (matchCnt == 1 && b != sw->imm0) {
                gvn_push(g, T2_GUARD_SHAPE, obj, T2_NONE, mShape, 0u, 0u, g->shapeEpoch, pt);
                if (mProto != 0u) {
                    gvn_push(g, T2_GUARD_PROTO, obj, T2_NONE, mProto, 0u, 0u, g->gcEpoch, pt);
                }
            }
        }
    }

    uint16_t nid = f->blocks[b].head;
    while (nid != T2_NONE) {
        uint16_t next = f->nodes[nid].nextInBlock;
        T2Node *n = &f->nodes[nid];
        if ((n->flags & T2F_DEAD) != 0u) { nid = next; continue; }

        for (int k = 0; k < 3; k++) {
            if (n->in[k] != T2_NONE) n->in[k] = gvn_resolve(g, n->in[k]);
        }

        uint16_t op = n->op;
        if (op == T2_GUARD_EPOCH) {
            if (g->epochGuardGc == g->gcEpoch && g->gcEpoch > 0u) {
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                g->epochGuardGc = g->gcEpoch;
            }
            nid = next; continue;
        }
        if (op == T2_CONST_ANY && !t2_const_any_is_prim(n->imm64)) {
            /* Heap-pointer constant (old-gen closure/string): never merge across GC safepoints
             * so we don't stretch live ranges into ChRootBlock slots or stale pointers across GC! */
            uint16_t hit = gvn_find(g, op, T2_NONE, T2_NONE, 0u, 0u, n->imm64, g->gcEpoch);
            if (hit != T2_NONE) {
                g->remap[nid] = hit;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, T2_NONE, T2_NONE, 0u, 0u, n->imm64, g->gcEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_GUARD_OBJ || op == T2_UNBOX_F64 || op == T2_UNBOX_I32 ||
            op == T2_I32_TO_F64 || op == T2_F64_TO_I32 ||
            op == T2_CONST_ANY || op == T2_CONST_F64 || op == T2_CONST_I32 || op == T2_CONST_BOOL ||
            op == T2_FADD || op == T2_FSUB || op == T2_FMUL || op == T2_FDIV ||
            op == T2_BIT_AND || op == T2_BIT_OR || op == T2_BIT_XOR) {
            /* Pure value-numbered expressions (epoch = 0) */
            uint16_t a0 = n->in[0], a1 = n->in[1];
            if ((op == T2_FADD || op == T2_FMUL || op == T2_BIT_AND || op == T2_BIT_OR || op == T2_BIT_XOR) && a0 > a1) {
                uint16_t t = a0; a0 = a1; a1 = t;
            }
            uint16_t hit = gvn_find(g, op, a0, a1, n->imm0, n->imm1, n->imm64, 0u);
            if (hit != T2_NONE) {
                g->remap[nid] = hit;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, a0, a1, n->imm0, n->imm1, n->imm64, 0u, nid);
            }
            nid = next; continue;
        }
        if (op == T2_GUARD_SHAPE_SET) {
            /* Subsumed if exact same SHAPE_SET or a stronger single T2_GUARD_SHAPE(obj, sk) already holds! */
            uint16_t hit = gvn_find(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->shapeEpoch);
            if (hit == T2_NONE) hit = gvn_find(g, T2_GUARD_SHAPE, n->in[0], T2_NONE, n->imm0, 0u, 0u, g->shapeEpoch);
            if (hit == T2_NONE) hit = gvn_find(g, T2_GUARD_SHAPE, n->in[0], T2_NONE, n->imm1, 0u, 0u, g->shapeEpoch);
            uint32_t s2 = (uint32_t)n->imm64, s3 = (uint32_t)(n->imm64 >> 32);
            if (hit == T2_NONE && s2 != 0u) hit = gvn_find(g, T2_GUARD_SHAPE, n->in[0], T2_NONE, s2, 0u, 0u, g->shapeEpoch);
            if (hit == T2_NONE && s3 != 0u) hit = gvn_find(g, T2_GUARD_SHAPE, n->in[0], T2_NONE, s3, 0u, 0u, g->shapeEpoch);
            if (hit != T2_NONE) {
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->shapeEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_GUARD_NOT_FROZEN) {
            uint16_t hit = T2_NONE;
            for (int32_t i = (int32_t)g->gvnLen - 1; i >= 0; i--) {
                const T2GvnEntry *e = &g->gvn[i];
                if (e->op == T2_GUARD_NOT_FROZEN && e->in0 == n->in[0] &&
                    e->memEpoch == g->shapeEpoch && (e->imm0 & n->imm0) == n->imm0) {
                    hit = e->valId; break;
                }
            }
            if (hit != T2_NONE) {
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, n->in[0], T2_NONE, n->imm0, 0u, 0u, g->shapeEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_GUARD_SHAPE || op == T2_GUARD_INLINE_CAP ||
            op == T2_GUARD_CLOSURE_FN || op == T2_GUARD_CL_NOPAD || op == T2_GUARD_EQ_VAL) {
            uint16_t hit = gvn_find(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->shapeEpoch);
            if (hit != T2_NONE) {
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->shapeEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_GUARD_PROTO || op == T2_GUARD_CLOSURE_ENV ||
            op == T2_GUARD_ARRAY_PROTO || op == T2_GUARD_FN_PROTO) {
            uint16_t hit = gvn_find(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->gcEpoch);
            if (hit != T2_NONE) {
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, n->imm64, g->gcEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_LOAD_GLOBAL) {
            uint16_t hit = gvn_find(g, op, T2_NONE, T2_NONE, n->imm0, n->imm1, n->imm64, g->globEpoch);
            if (hit != T2_NONE) {
                g->remap[nid] = hit;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, T2_NONE, T2_NONE, n->imm0, n->imm1, n->imm64, g->globEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_LOAD_CLOSURE_PROTO || op == T2_LOAD_FN_OWN_SLOT) {
            uint16_t hit = gvn_find(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, 0u, g->memEpoch);
            if (hit != T2_NONE) {
                g->remap[nid] = hit;
                n->flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            } else {
                gvn_push(g, op, n->in[0], T2_NONE, n->imm0, n->imm1, 0u, g->memEpoch, nid);
            }
            nid = next; continue;
        }
        if (op == T2_LOAD_SLOT) {
            uint16_t obj = n->in[0];
            uint16_t slot = (uint16_t)n->imm0;
            uint32_t atom = n->imm1;
            uint16_t hit = T2_NONE;
            for (int32_t i = (int32_t)g->fieldsLen - 1; i >= 0; i--) {
                const T2FieldEntry *fe = &g->fields[i];
                if (fe->validEpoch != g->memEpoch) break;
                if (fe->objId == T2_NONE) {
                    /* Alias-safe kill sentinel for atom (or 0 = kill all) */
                    if (fe->atom == 0u || atom == 0u || fe->atom == atom) break;
                    continue;
                }
                if (fe->objId == obj && fe->slot == slot && fe->atom == atom) {
                    hit = fe->valId;
                    break;
                }
            }
            if (hit != T2_NONE) {
                uint8_t hty = f->nodes[hit].type;
                if (hty == T2_TY_ANY) {
                    g->remap[nid] = hit;
                    n->flags |= T2F_DEAD;
                    t2_unlink_node(f, nid);
                } else if (hty == T2_TY_F64 || hty == T2_TY_I32 || hty == T2_TY_BOOL || hty == T2_TY_OBJ32) {
                    n->op = (hty == T2_TY_F64) ? T2_BOX_F64
                          : (hty == T2_TY_I32) ? T2_BOX_I32
                          : (hty == T2_TY_BOOL) ? T2_BOX_BOOL : T2_BOX_OBJ32;
                    n->in[0] = hit;
                    n->imm0 = n->imm1 = 0u;
                    n->flags = 0u;
                }
            } else if (g->fieldsLen < 1024u) {
                g->fields[g->fieldsLen++] = (T2FieldEntry){ obj, slot, atom, nid, g->memEpoch };
            }
            nid = next; continue;
        }
        if (op == T2_STORE_SLOT || op == T2_STORE_SLOT_ADD) {
            uint16_t obj = n->in[0];
            uint16_t val = n->in[1];
            uint16_t slot = (uint16_t)n->imm0;
            uint32_t atom = (uint32_t)n->imm64;
            /* Write-barrier elision ONLY for values guaranteed never to allocate/point to nursery! */
            uint8_t vty = f->nodes[val].type;
            int noWb = 0;
            if (vty == T2_TY_BOOL) {
                noWb = 1;
            } else if (f->nodes[val].op == T2_CONST_I32) {
                int32_t iv = (int32_t)f->nodes[val].imm0;
                if (iv >= -268435456 && iv <= 268435455) noWb = 1;
            } else if (f->nodes[val].op == T2_CONST_F64) {
                double dv = 0.0; memcpy(&dv, &f->nodes[val].imm64, 8);
                int32_t iv = (int32_t)dv;
                if (f->nodes[val].imm64 != UINT64_C(0x8000000000000000) &&
                    (double)iv == dv && iv >= -268435456 && iv <= 268435455) {
                    noWb = 1;
                }
            } else if (f->nodes[val].op == T2_CONST_ANY &&
                       (f->nodes[val].imm64 == CH_ETAG_UNDEFINED || f->nodes[val].imm64 == CH_ETAG_NULL ||
                        f->nodes[val].imm64 == CH_ETAG_FALSE || f->nodes[val].imm64 == CH_ETAG_TRUE)) {
                noWb = 1;
            }
            if (noWb) n->flags |= T2F_NO_WB;
            if (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32) {
                g->gcEpoch = ++g->nextEpoch;
                g->globEpoch = ++g->nextEpoch;
            }
            if (op == T2_STORE_SLOT_ADD) {
                /* Shape changed: bump mem/shape/glob epochs and record new shape! */
                g->memEpoch   = ++g->nextEpoch;
                g->shapeEpoch = ++g->nextEpoch;
                g->globEpoch  = ++g->nextEpoch;
                gvn_push(g, T2_GUARD_SHAPE, obj, T2_NONE, n->imm1, 0u, 0u, g->shapeEpoch, nid);
            } else {
                if (t2_atom_in_glob_reads(g, atom)) g->globEpoch = ++g->nextEpoch;
                if (g->fieldsLen < 1024u) {
                    /* Append-only alias-safe kill sentinel for `atom` (never mutates parent entries!) */
                    g->fields[g->fieldsLen++] = (T2FieldEntry){ T2_NONE, 0u, atom, T2_NONE, g->memEpoch };
                }
            }
            if (g->fieldsLen < 1024u) {
                g->fields[g->fieldsLen++] = (T2FieldEntry){ obj, slot, atom, val, g->memEpoch };
            }
            nid = next; continue;
        }
        /* Propagate fine-grained effect epochs for remaining ops */
        uint8_t ne = t2_node_effects(f, g, n);
        if ((ne & T2_EFF_MEM) != 0u)   g->memEpoch   = ++g->nextEpoch;
        if ((ne & T2_EFF_SHAPE) != 0u) g->shapeEpoch = ++g->nextEpoch;
        if ((ne & T2_EFF_GC) != 0u)    g->gcEpoch    = ++g->nextEpoch;
        if ((ne & (T2_EFF_GLOB | T2_EFF_GC)) != 0u) g->globEpoch = ++g->nextEpoch;
        nid = next;
    }

    for (uint16_t c = f->blocks[b].domChild; c != T2_NONE; c = f->blocks[c].domSibling) {
        t2_gvn_dfs(g, c);
    }

    g->gvnLen = savedGvn;
    g->fieldsLen = savedFields;
    g->memEpoch = savedMem;
    g->shapeEpoch = savedShape;
    g->gcEpoch = savedGc;
    g->globEpoch = savedGlob;
    g->epochGuardGc = savedEpGuard;
}

static void t2_gvn_load_elim(T2Func *f) {
    if (f->fail || f->rpoCount == 0u) return;
    T2GvnCtx *g = (T2GvnCtx *)calloc(1, sizeof(T2GvnCtx));
    uint16_t *remap = (uint16_t *)malloc((size_t)f->numNodes * sizeof(uint16_t));
    if (!g || !remap) { free(g); free(remap); return; }
    for (uint32_t i = 0; i < f->numNodes; i++) remap[i] = (uint16_t)i;
    g->f = f;
    g->remap = remap;
    /* Collect atoms read by T2_LOAD_GLOBAL so unrelated T2_STORE_SLOT never kills T2_LOAD_GLOBAL */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            const T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u || n->op != T2_LOAD_GLOBAL) continue;
            uint32_t ga = (uint32_t)n->imm64;
            if (ga == 0u) { g->globAtomsOverflow = 1u; break; }
            int dup = 0;
            for (uint32_t k = 0; k < g->numGlobAtoms; k++) {
                if (g->globAtoms[k] == ga) { dup = 1; break; }
            }
            if (!dup) {
                if (g->numGlobAtoms < 64u) g->globAtoms[g->numGlobAtoms++] = ga;
                else { g->globAtomsOverflow = 1u; break; }
            }
        }
        if (g->globAtomsOverflow) break;
    }
    /* Precompute per-block effect masks */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        uint8_t eff = 0u;
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            const T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            eff |= t2_node_effects(f, g, n);
        }
        g->blkEff[b] = eff;
    }
    g->memEpoch = 1u;
    g->shapeEpoch = 2u;
    g->gcEpoch = 3u;
    g->globEpoch = 4u;
    g->nextEpoch = 4u;
    g->epochGuardGc = 0u;
    t2_gvn_dfs(g, 0u);
    for (uint32_t i = 0; i < f->numNodes; i++) {
        uint16_t r = remap[i];
        while (remap[r] != r) r = remap[r];
        remap[i] = r;
    }
    t2_remap_all_refs(f, remap);
    free(g);
    free(remap);
}

/* Loop-Invariant Code Motion (LICM): hoists loop-invariant constants, guards, globals, and
 * unmodified object slot reads out of single-preheader natural loops! */
static void t2_licm(T2Func *f) {
    if (f->fail) return;
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t hdr = f->rpoOrder[ri];
        T2Block *bh = &f->blocks[hdr];
        if (!bh->isLoopHeader) continue;

        /* Find unique outside entry predecessor (preheader) */
        uint16_t pre = T2_NONE;
        uint32_t outPreds = 0;
        for (uint16_t pi = 0; pi < bh->numPreds; pi++) {
            uint16_t p = bh->preds[pi];
            if (!t2_dominates(f, hdr, p)) {
                pre = p;
                outPreds++;
            }
        }
        if (outPreds != 1u || pre == T2_NONE || !t2_dominates(f, pre, hdr)) continue;
        /* Only hoist into pre if pre jumps unconditionally to hdr (single successor = hdr) */
        if (f->blocks[pre].numSuccs != 1u) continue;

        /* Summarize side effects inside this loop */
        int loopHasCall = 0, loopHasStoreAdd = 0, loopHasSetProto = 0, loopWritesGlobal = 0;
        int loopHasSafepoint = 0;
        uint32_t writtenAtoms[64];
        uint32_t nWrittenAtoms = 0;
        int writtenAllAtoms = 0;

        uint16_t loopBlks[T2_MAX_BLOCKS];
        uint32_t nLoopBlks = 0;
        for (uint32_t bi = 0; bi < f->rpoCount; bi++) {
            uint16_t b = f->rpoOrder[bi];
            if (f->blocks[b].loopHeader != hdr && !t2_dominates(f, hdr, b)) continue;
            if (f->blocks[b].loopDepth < bh->loopDepth) continue;
            loopBlks[nLoopBlks++] = b;
            for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
                T2Node *n = &f->nodes[nid];
                if ((n->flags & T2F_DEAD) != 0u) continue;
                if (n->op == T2_STORE_SLOT) {
                    uint32_t at = (uint32_t)n->imm64;
                    if (at == 0u) writtenAllAtoms = 1;
                    else if (nWrittenAtoms < 64u) writtenAtoms[nWrittenAtoms++] = at;
                    else writtenAllAtoms = 1;
                    uint8_t vty = (n->in[1] != T2_NONE) ? f->nodes[n->in[1]].type : T2_TY_ANY;
                    if (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32) loopHasSafepoint = 1;
                } else if (n->op == T2_STORE_SLOT_ADD) {
                    loopHasStoreAdd = 1;
                    writtenAllAtoms = 1;
                    loopWritesGlobal = 1;
                    uint8_t vty = (n->in[1] != T2_NONE) ? f->nodes[n->in[1]].type : T2_TY_ANY;
                    if (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32) loopHasSafepoint = 1;
                } else if (n->op == T2_SET_PROTO) {
                    loopHasSetProto = 1;
                    loopHasSafepoint = 1;
                } else if (n->op == T2_SET_GLOBAL_GENERIC) {
                    loopWritesGlobal = 1;
                    loopHasSafepoint = 1;
                } else if ((n->flags & T2F_SIDE_EFF) != 0u || n->op == T2_CALL ||
                           n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
                    loopHasCall = 1;
                    loopHasSafepoint = 1;
                    writtenAllAtoms = 1;
                    loopWritesGlobal = 1;
                } else if ((n->flags & T2F_SAFEPOINT) != 0u) {
                    loopHasSafepoint = 1;
                }
            }
        }

        /* Hoist invariant nodes from hdr (unconditional) + pure constants/VM-wide globals/epoch
         * guards from all dominated body blocks of this loop! */
        uint16_t preTerm = f->blocks[pre].tail;
        uint16_t preFs = f->blocks[pre].exitFrameState;
        int moved = 1;
        uint32_t iter = 0;
        while (moved && iter++ < 4u) {
            moved = 0;
            for (uint32_t li = 0; li < nLoopBlks; li++) {
                uint16_t b = loopBlks[li];
                int isHdr = (b == hdr);
                uint16_t nid = f->blocks[b].head;
                while (nid != T2_NONE) {
                    uint16_t next = f->nodes[nid].nextInBlock;
                    T2Node *n = &f->nodes[nid];
                    if ((n->flags & T2F_DEAD) != 0u) { nid = next; continue; }
                    uint16_t op = n->op;

                    int canHoist = 0;
                    if (preFs != T2_NONE) {
                        if (op == T2_GUARD_EPOCH && !loopHasCall && !loopHasSafepoint) {
                            canHoist = 1;
                        } else if (op == T2_LOAD_GLOBAL && !loopHasCall && !loopHasSafepoint && !loopWritesGlobal) {
                            uint32_t ga = (uint32_t)n->imm64;
                            int isWritten = writtenAllAtoms || (ga == 0u);
                            if (!isWritten) {
                                for (uint32_t wi = 0; wi < nWrittenAtoms; wi++) {
                                    if (writtenAtoms[wi] == ga) { isWritten = 1; break; }
                                }
                            }
                            if (!isWritten) canHoist = 1;
                        } else if (isHdr) {
                            if (op == T2_GUARD_OBJ || op == T2_UNBOX_F64) canHoist = 1;
                            else if ((op == T2_GUARD_SHAPE || op == T2_GUARD_SHAPE_SET) && !loopHasCall && !loopHasStoreAdd) canHoist = 1;
                            else if (op == T2_GUARD_PROTO && !loopHasCall && !loopHasSetProto && !loopHasSafepoint) canHoist = 1;
                            else if (op == T2_GUARD_NOT_FROZEN && !loopHasCall) canHoist = 1;
                            else if (op == T2_LOAD_SLOT && !loopHasCall && !loopHasStoreAdd && !writtenAllAtoms && n->imm1 != 0u) {
                                int isWritten = 0;
                                for (uint32_t wi = 0; wi < nWrittenAtoms; wi++) {
                                    if (writtenAtoms[wi] == n->imm1) { isWritten = 1; break; }
                                }
                                if (!isWritten) canHoist = 1;
                            }
                        }
                    }
                    if (canHoist) {
                        /* All inputs must be defined strictly outside the loop (dominate pre!) */
                        int allInv = 1;
                        for (int k = 0; k < 3; k++) {
                            uint16_t inp = n->in[k];
                            if (inp == T2_NONE) continue;
                            uint16_t ib = f->nodes[inp].block;
                            if (ib == T2_NONE || !t2_dominates(f, ib, pre)) { allInv = 0; break; }
                        }
                        if (allInv) {
                            if ((n->flags & T2F_DEOPT) != 0u || op == T2_LOAD_SLOT) n->frameState = preFs;
                            t2_unlink_node(f, nid);
                            if (preTerm != T2_NONE && t2_is_terminator(f->nodes[preTerm].op)) {
                                t2_insert_before(f, pre, preTerm, nid);
                            } else {
                                t2_append_node(f, pre, nid);
                            }
                            moved = 1;
                        }
                    }
                    nid = next;
                }
            }
        }
    }
}

/* Merge linear single-predecessor basic block chains (`B -> JUMP S` where S has 1 pred and no PHIs).
 * Eliminates inlining glue jumps and unlocks cross-inline T2_LOAD_SLOT_F64 / T2_LOAD_SLOT_OBJ fusion! */
static void t2_merge_blocks(T2Func *f) {
    if (f->fail || f->rpoCount == 0u) return;
    int anyMerged = 0;
    int changed = 1;
    uint32_t iter = 0;
    while (changed && iter++ < 8u) {
        changed = 0;
        for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
            uint16_t b = f->rpoOrder[ri];
            T2Block *bb = &f->blocks[b];
            if (bb->numSuccs != 1u || bb->tail == T2_NONE) continue;
            uint16_t jid = bb->tail;
            if (f->nodes[jid].op != T2_JUMP) continue;
            uint16_t s = (uint16_t)f->nodes[jid].imm0;
            if (s == b || s == 0u || s >= f->numBlocks) continue;
            T2Block *sb = &f->blocks[s];
            if (sb->numPreds != 1u || sb->preds[0] != b) continue;
            /* Ensure s has no live T2_PHI (t2_simplify already collapses 1-pred PHIs) */
            int hasPhi = 0;
            for (uint16_t cur = sb->head; cur != T2_NONE; cur = f->nodes[cur].nextInBlock) {
                if ((f->nodes[cur].flags & T2F_DEAD) != 0u) continue;
                if (f->nodes[cur].op == T2_PHI) hasPhi = 1;
                break;
            }
            if (hasPhi) continue;

            /* Remove JUMP s from b */
            f->nodes[jid].flags |= T2F_DEAD;
            t2_unlink_node(f, jid);

            /* Splice s's instruction list onto the end of b */
            if (sb->head != T2_NONE) {
                for (uint16_t cur = sb->head; cur != T2_NONE; cur = f->nodes[cur].nextInBlock) {
                    f->nodes[cur].block = b;
                }
                if (bb->tail != T2_NONE) {
                    f->nodes[bb->tail].nextInBlock = sb->head;
                    f->nodes[sb->head].prevInBlock = bb->tail;
                    bb->tail = sb->tail;
                } else {
                    bb->head = sb->head;
                    bb->tail = sb->tail;
                }
                sb->head = T2_NONE;
                sb->tail = T2_NONE;
            }
            bb->exitFrameState = sb->exitFrameState;

            /* Redirect s's outgoing edges to originate from b */
            bb->numSuccs = sb->numSuccs;
            for (uint16_t si = 0; si < sb->numSuccs; si++) {
                uint16_t u = sb->succs[si];
                bb->succs[si] = u;
                T2Block *ub = &f->blocks[u];
                for (uint16_t pi = 0; pi < ub->numPreds; pi++) {
                    if (ub->preds[pi] == s) ub->preds[pi] = b;
                }
                for (uint16_t cur = ub->head; cur != T2_NONE; cur = f->nodes[cur].nextInBlock) {
                    T2Node *pn = &f->nodes[cur];
                    if ((pn->flags & T2F_DEAD) != 0u) continue;
                    if (pn->op != T2_PHI) break;
                    for (uint16_t k = 0; k < pn->extraLen; k += 2u) {
                        if (f->extraPool[pn->extraOff + k] == s) f->extraPool[pn->extraOff + k] = b;
                    }
                }
            }
            sb->numPreds = 0u;
            sb->numSuccs = 0u;
            changed = 1;
            anyMerged = 1;
        }
    }
    if (anyMerged) t2_analyze_cfg(f);
}

/* Fuse single-IR-use T2_LOAD_SLOT + T2_UNBOX_F64 / T2_GUARD_OBJ in the same block into
 * T2_LOAD_SLOT_F64 / T2_LOAD_SLOT_OBJ (eliminating SmallValue->JSValue->F64/OBJ32 roundtrips!). */
static int t2_fs_chain_valid_and_excludes(
    const T2Func *f, uint16_t fsId, uint16_t excludeId, const uint16_t *remap
) {
    if (fsId == T2_NONE || fsId >= f->numFrameStates) return 0;
    for (uint16_t fsi = fsId; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
        const T2FrameState *fs = &f->frameStates[fsi];
        uint16_t specials[3] = { fs->thisValNode, fs->closureNode, fs->newTargetNode };
        for (int k = 0; k < 3; k++) {
            uint16_t v = specials[k];
            if (v != T2_NONE) { while (remap[v] != v) v = remap[v]; }
            if (v == excludeId) return 0;
            if (v != T2_NONE && (f->nodes[v].flags & T2F_DEAD) != 0u) return 0;
        }
        for (uint8_t k = 0; k < fs->numLiveRegs; k++) {
            uint16_t v = f->fsRegs[fs->liveOff + k].nodeId;
            if (v != T2_NONE) { while (remap[v] != v) v = remap[v]; }
            if (v == excludeId) return 0;
            if (v != T2_NONE && (f->nodes[v].flags & T2F_DEAD) != 0u) return 0;
        }
    }
    const T2FrameState *tfs = &f->frameStates[fsId];
    for (uint16_t v = 0; v < tfs->numVObjs; v++) {
        const T2FsVObj *vo = &f->fsVObjs[tfs->vobjOff + v];
        uint16_t pv = vo->protoNodeId;
        if (pv != T2_NONE) { while (remap[pv] != pv) pv = remap[pv]; }
        if (pv == excludeId) return 0;
        if (pv != T2_NONE && (f->nodes[pv].flags & T2F_DEAD) != 0u) return 0;
        for (uint16_t s = 0; s < vo->numSlots; s++) {
            uint16_t sv = vo->slotNodes[s];
            if (sv != T2_NONE) { while (remap[sv] != sv) sv = remap[sv]; }
            if (sv == excludeId) return 0;
            if (sv != T2_NONE && (f->nodes[sv].flags & T2F_DEAD) != 0u) return 0;
        }
    }
    return 1;
}

static void t2_fuse_typed_loads(T2Func *f) {
    if (f->fail || f->numNodes == 0u) return;
    uint16_t *useCnt = (uint16_t *)calloc(f->numNodes, sizeof(uint16_t));
    uint16_t *soleUser = (uint16_t *)malloc((size_t)f->numNodes * sizeof(uint16_t));
    uint16_t *remap = (uint16_t *)malloc((size_t)f->numNodes * sizeof(uint16_t));
    if (!useCnt || !soleUser || !remap) {
        free(useCnt); free(soleUser); free(remap);
        return;
    }
    for (uint32_t i = 0; i < f->numNodes; i++) { soleUser[i] = T2_NONE; remap[i] = (uint16_t)i; }

    /* Count all IR-node uses (excluding FrameState references) */
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            const T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            for (int k = 0; k < 3; k++) {
                uint16_t u = n->in[k];
                if (u != T2_NONE && u < f->numNodes) { useCnt[u]++; soleUser[u] = nid; }
            }
            if (n->op == T2_PHI) {
                for (uint16_t k = 0; k < n->extraLen; k += 2u) {
                    uint16_t u = (uint16_t)f->extraPool[n->extraOff + k + 1u];
                    if (u != T2_NONE && u < f->numNodes) { useCnt[u]++; soleUser[u] = nid; }
                }
            } else if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
                for (uint16_t k = 0; k < n->extraLen; k++) {
                    uint16_t u = (uint16_t)f->extraPool[n->extraOff + k];
                    if (u != T2_NONE && u < f->numNodes) { useCnt[u]++; soleUser[u] = nid; }
                }
            }
        }
    }

    int anyFused = 0;
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *ld = &f->nodes[nid];
            if ((ld->flags & T2F_DEAD) != 0u || ld->op != T2_LOAD_SLOT) continue;
            if (useCnt[nid] != 1u || ld->frameState == T2_NONE) continue;
            uint16_t uid = soleUser[nid];
            if (uid == T2_NONE || f->nodes[uid].block != b) continue;
            T2Node *un = &f->nodes[uid];
            if (un->op != T2_UNBOX_F64 && un->op != T2_GUARD_OBJ) continue;
            /* Verify no side effects between ld and un in block b */
            int ok = 0;
            for (uint16_t cur = ld->nextInBlock; cur != T2_NONE; cur = f->nodes[cur].nextInBlock) {
                if (cur == uid) { ok = 1; break; }
                if ((f->nodes[cur].flags & T2F_SIDE_EFF) != 0u) break;
            }
            if (!ok) continue;
            if (!t2_fs_chain_valid_and_excludes(f, ld->frameState, nid, remap)) continue;

            if (un->op == T2_UNBOX_F64) {
                ld->op = T2_LOAD_SLOT_F64;
                ld->type = T2_TY_F64;
            } else {
                ld->op = T2_LOAD_SLOT_OBJ;
                ld->type = T2_TY_OBJ32;
            }
            ld->flags |= T2F_DEOPT;
            remap[uid] = nid;
            un->flags |= T2F_DEAD;
            t2_unlink_node(f, uid);
            anyFused = 1;
        }
    }

    if (anyFused) {
        for (uint32_t i = 0; i < f->numNodes; i++) {
            uint16_t r = remap[i];
            while (remap[r] != r) r = remap[r];
            remap[i] = r;
        }
        t2_remap_all_refs(f, remap);
    }
    free(useCnt);
    free(soleUser);
    free(remap);
}

/* Dead Code Elimination (DCE): marks all nodes not reachable from roots or live FrameStates dead. */
static void t2_dce(T2Func *f) {
    if (f->fail) return;
    uint8_t live[T2_MAX_NODES];
    uint16_t wl[T2_MAX_NODES];
    uint32_t wlLen = 0;
    memset(live, 0, f->numNodes);

    #define T2_MARK_LIVE(id) do { \
        uint16_t _id = (id); \
        if (_id != T2_NONE && _id < f->numNodes && !live[_id]) { \
            live[_id] = 1u; \
            wl[wlLen++] = _id; \
        } \
    } while (0)

    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            if ((n->flags & (T2F_PINNED | T2F_DEOPT | T2F_SIDE_EFF)) != 0u || t2_is_terminator(n->op)) {
                T2_MARK_LIVE(nid);
            }
        }
    }

    while (wlLen > 0u) {
        uint16_t id = wl[--wlLen];
        T2Node *n = &f->nodes[id];
        for (int k = 0; k < 3; k++) T2_MARK_LIVE(n->in[k]);
        if (n->op == T2_PHI) {
            for (uint16_t i = 0; i < n->extraLen; i += 2u) {
                T2_MARK_LIVE((uint16_t)f->extraPool[n->extraOff + i + 1u]);
            }
        } else if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
            for (uint16_t i = 0; i < n->extraLen; i++) {
                T2_MARK_LIVE((uint16_t)f->extraPool[n->extraOff + i]);
            }
        }
        if ((n->flags & T2F_DEOPT) != 0u && n->frameState != T2_NONE) {
            /* Keep every SSA value needed by the deopt frame chain and its virtual objects live! */
            for (uint16_t fsi = n->frameState; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
                const T2FrameState *fs = &f->frameStates[fsi];
                T2_MARK_LIVE(fs->thisValNode);
                T2_MARK_LIVE(fs->closureNode);
                T2_MARK_LIVE(fs->newTargetNode);
                for (uint8_t k = 0; k < fs->numLiveRegs; k++) {
                    T2_MARK_LIVE(f->fsRegs[fs->liveOff + k].nodeId);
                }
            }
            const T2FrameState *tfs = &f->frameStates[n->frameState];
            for (uint16_t v = 0; v < tfs->numVObjs; v++) {
                const T2FsVObj *vo = &f->fsVObjs[tfs->vobjOff + v];
                T2_MARK_LIVE(vo->protoNodeId);
                for (uint16_t s = 0; s < vo->numSlots; s++) {
                    T2_MARK_LIVE(vo->slotNodes[s]);
                }
            }
        }
    }
    #undef T2_MARK_LIVE

    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        uint16_t nid = f->blocks[b].head;
        while (nid != T2_NONE) {
            uint16_t next = f->nodes[nid].nextInBlock;
            if (!live[nid] && (f->nodes[nid].flags & T2F_DEAD) == 0u) {
                f->nodes[nid].flags |= T2F_DEAD;
                t2_unlink_node(f, nid);
            }
            nid = next;
        }
    }
}

/* =========================================================================
 * Section 8: Whole-Function Linear-Scan ARM64 Register Allocator
 * ========================================================================= */

/* Allocatable GP regs (15 total):
 *   Caller-saved (12): x2..x8, x11..x15
 *   Callee-saved  (3): x21, x24, x25
 * Scratch GP regs reserved for codegen (NEVER allocated): x0, x1, x9, x10, x16, x17
 * Pinned GP regs: x19=VM, x20=FP, x22=REGS, x23=CAGE, x26=TAGBASE, x27=HELPERS, x28=UNDEF */
#define T2_NUM_GP_CALLER 12u
#define T2_NUM_GP_CALLEE 3u
#define T2_NUM_GP_TOTAL  15u

static const uint8_t kT2GpRegs[T2_NUM_GP_TOTAL] = {
    2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, /* caller-saved: idx 0..11 */
    21, 24, 25                                /* callee-saved: idx 12..14 */
};

/* Allocatable FP regs (29 total):
 *   Caller-saved (21): d3..d7, d16..d31
 *   Callee-saved  (8): d8..d15
 * Scratch FP regs reserved for codegen: d0, d1, d2 */
#define T2_NUM_FP_CALLER 21u
#define T2_NUM_FP_CALLEE 8u
#define T2_NUM_FP_TOTAL  29u

static const uint8_t kT2FpRegs[T2_NUM_FP_TOTAL] = {
    3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, /* caller-saved: 0..20 */
    8, 9, 10, 11, 12, 13, 14, 15                                                    /* callee-saved: 21..28 */
};

static inline int t2_is_callee_gp(uint8_t r) { return r == 21u || r == 24u || r == 25u; }
static inline int t2_is_callee_fp(uint8_t r) { return r >= 8u && r <= 15u; }

#define T2_BITSET_WORDS ((T2_MAX_NODES + 63u) / 64u)

static inline void bs_set(uint64_t *bs, uint16_t id) {
    if (id < T2_MAX_NODES) bs[id >> 6] |= (UINT64_C(1) << (id & 63u));
}
static inline int bs_get(const uint64_t *bs, uint16_t id) {
    return (id < T2_MAX_NODES) ? (int)((bs[id >> 6] >> (id & 63u)) & 1u) : 0;
}

typedef struct {
    uint16_t nodeId;
    uint16_t startPos;
    uint16_t endPos;
    uint8_t  isFp;
    uint8_t  crossesSafepoint;
} T2Interval;

static int t2_cmp_interval_start(const void *pa, const void *pb) {
    const T2Interval *a = (const T2Interval *)pa;
    const T2Interval *b = (const T2Interval *)pb;
    if (a->startPos != b->startPos) return (a->startPos < b->startPos) ? -1 : 1;
    if (a->endPos != b->endPos) return (a->endPos < b->endPos) ? -1 : 1;
    return (a->nodeId < b->nodeId) ? -1 : (a->nodeId > b->nodeId ? 1 : 0);
}

static void t2_regalloc(T2Func *f, uint16_t *nodePos, uint64_t **outBlkLiveOut) {
    *outBlkLiveOut = NULL;
    if (f->fail || f->rpoCount == 0u) return;

    uint16_t blkStart[T2_MAX_BLOCKS], blkEnd[T2_MAX_BLOCKS];
    uint16_t spPositions[T2_MAX_NODES];
    uint32_t numSpPos = 0;

    /* Step 1: Linearize instruction positions in RPO order (step 2 to leave room for edge moves) */
    uint16_t curPos = 0;
    for (uint32_t i = 0; i < f->numNodes; i++) nodePos[i] = T2_NONE;
    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        blkStart[b] = curPos;
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            if ((f->nodes[nid].flags & T2F_DEAD) != 0u) continue;
            nodePos[nid] = curPos;
            if ((f->nodes[nid].flags & T2F_SAFEPOINT) != 0u) {
                spPositions[numSpPos++] = curPos;
            }
            curPos += 2u;
        }
        blkEnd[b] = curPos;
        curPos += 2u;
    }

    /* Step 2: Exact backward dataflow liveness across CFG blocks */
    uint32_t nb = f->numBlocks;
    uint64_t *liveIn = (uint64_t *)calloc((size_t)nb * T2_BITSET_WORDS, sizeof(uint64_t));
    uint64_t *liveOut = (uint64_t *)calloc((size_t)nb * T2_BITSET_WORDS, sizeof(uint64_t));
    uint64_t *blkUse = (uint64_t *)calloc((size_t)nb * T2_BITSET_WORDS, sizeof(uint64_t));
    uint64_t *blkDef = (uint64_t *)calloc((size_t)nb * T2_BITSET_WORDS, sizeof(uint64_t));
    if (!liveIn || !liveOut || !blkUse || !blkDef) {
        free(liveIn); free(blkUse); free(blkDef);
    *outBlkLiveOut = liveOut;
        f->fail = 1; return;
    }

    uint32_t nWords = (f->numNodes + 63u) / 64u;
    if (nWords == 0u) nWords = 1u;

    #define T2_USE_IN_BLK(b, u) do { \
        uint16_t _u = (u); \
        if (_u != T2_NONE && _u < f->numNodes && f->nodes[_u].type != T2_TY_VOID && f->nodes[_u].type != T2_TY_VOBJ) { \
            if (!bs_get(&blkDef[(size_t)(b) * T2_BITSET_WORDS], _u)) { \
                bs_set(&blkUse[(size_t)(b) * T2_BITSET_WORDS], _u); \
            } \
        } \
    } while (0)

    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            if (n->op != T2_PHI) {
                for (int k = 0; k < 3; k++) T2_USE_IN_BLK(b, n->in[k]);
                if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
                    for (uint16_t k = 0; k < n->extraLen; k++) T2_USE_IN_BLK(b, (uint16_t)f->extraPool[n->extraOff + k]);
                }
                if ((n->flags & T2F_DEOPT) != 0u && n->frameState != T2_NONE) {
                    for (uint16_t fsi = n->frameState; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
                        const T2FrameState *fs = &f->frameStates[fsi];
                        T2_USE_IN_BLK(b, fs->thisValNode);
                        T2_USE_IN_BLK(b, fs->closureNode);
                        T2_USE_IN_BLK(b, fs->newTargetNode);
                        for (uint8_t k = 0; k < fs->numLiveRegs; k++) T2_USE_IN_BLK(b, f->fsRegs[fs->liveOff + k].nodeId);
                    }
                    const T2FrameState *tfs = &f->frameStates[n->frameState];
                    for (uint16_t v = 0; v < tfs->numVObjs; v++) {
                        const T2FsVObj *vo = &f->fsVObjs[tfs->vobjOff + v];
                        T2_USE_IN_BLK(b, vo->protoNodeId);
                        for (uint16_t s = 0; s < vo->numSlots; s++) T2_USE_IN_BLK(b, vo->slotNodes[s]);
                    }
                }
            }
            if (n->type != T2_TY_VOID && n->type != T2_TY_VOBJ) {
                bs_set(&blkDef[(size_t)b * T2_BITSET_WORDS], nid);
            }
        }
    }
    #undef T2_USE_IN_BLK

    /* Fixed point backward liveness including PHI uses on predecessor exits */
    int changed = 1;
    uint32_t iters = 0;
    while (changed && iters++ < 64u) {
        changed = 0;
        for (int32_t ri = (int32_t)f->rpoCount - 1; ri >= 0; ri--) {
            uint16_t b = f->rpoOrder[ri];
            uint64_t *lo = &liveOut[(size_t)b * T2_BITSET_WORDS];
            uint64_t *li = &liveIn[(size_t)b * T2_BITSET_WORDS];
            const uint64_t *bu = &blkUse[(size_t)b * T2_BITSET_WORDS];
            const uint64_t *bd = &blkDef[(size_t)b * T2_BITSET_WORDS];
            T2Block *blk = &f->blocks[b];

            for (uint16_t si = 0; si < blk->numSuccs; si++) {
                uint16_t s = blk->succs[si];
                const uint64_t *sli = &liveIn[(size_t)s * T2_BITSET_WORDS];
                for (uint32_t w = 0; w < nWords; w++) {
                    uint64_t nv = lo[w] | sli[w];
                    if (nv != lo[w]) { lo[w] = nv; changed = 1; }
                }
                /* PHI outputs in s are defined at entry of s, not live-out of b;
                 * PHI inputs from edge (b -> s) ARE live-out of b! */
                for (uint16_t nid = f->blocks[s].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
                    T2Node *pn = &f->nodes[nid];
                    if ((pn->flags & T2F_DEAD) != 0u) continue;
                    if (pn->op != T2_PHI) break;
                    for (uint16_t k = 0; k < pn->extraLen; k += 2u) {
                        if (f->extraPool[pn->extraOff + k] == b) {
                            uint16_t pv = (uint16_t)f->extraPool[pn->extraOff + k + 1u];
                            if (pv != T2_NONE && f->nodes[pv].type != T2_TY_VOID && f->nodes[pv].type != T2_TY_VOBJ) {
                                if (!bs_get(lo, pv)) { bs_set(lo, pv); changed = 1; }
                            }
                        }
                    }
                }
            }
            for (uint32_t w = 0; w < nWords; w++) {
                uint64_t nv = bu[w] | (lo[w] & ~bd[w]);
                if (nv != li[w]) { li[w] = nv; changed = 1; }
            }
        }
    }

    /* Step 3: Build [startPos, endPos] live intervals */
    for (uint32_t id = 0; id < f->numNodes; id++) {
        f->assign[id].kind = T2_LOC_NONE;
        f->assign[id].startPos = T2_NONE;
        f->assign[id].endPos = 0u;
        f->assign[id].hasSpill = 0u;
        f->assign[id].crossesSafepoint = 0u;
        if ((f->nodes[id].flags & T2F_DEAD) == 0u && f->nodes[id].type == T2_TY_VOBJ) {
            f->assign[id].kind = T2_LOC_VOBJ;
        }
    }

    #define T2_EXTEND_IV(v, p) do { \
        uint16_t _v = (v); uint16_t _p = (p); \
        if (_v != T2_NONE && _v < f->numNodes && f->nodes[_v].type != T2_TY_VOID && f->nodes[_v].type != T2_TY_VOBJ) { \
            if (f->assign[_v].startPos == T2_NONE || _p < f->assign[_v].startPos) f->assign[_v].startPos = _p; \
            if (_p > f->assign[_v].endPos) f->assign[_v].endPos = _p; \
        } \
    } while (0)

    for (uint32_t ri = 0; ri < f->rpoCount; ri++) {
        uint16_t b = f->rpoOrder[ri];
        const uint64_t *li = &liveIn[(size_t)b * T2_BITSET_WORDS];
        const uint64_t *lo = &liveOut[(size_t)b * T2_BITSET_WORDS];
        for (uint32_t w = 0; w < nWords; w++) {
            uint64_t m = li[w];
            while (m != 0u) {
                uint32_t bit = (uint32_t)__builtin_ctzll(m);
                m &= m - 1u;
                T2_EXTEND_IV((uint16_t)(w * 64u + bit), blkStart[b]);
            }
            m = lo[w];
            while (m != 0u) {
                uint32_t bit = (uint32_t)__builtin_ctzll(m);
                m &= m - 1u;
                T2_EXTEND_IV((uint16_t)(w * 64u + bit), blkEnd[b]);
            }
        }
        for (uint16_t nid = f->blocks[b].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
            T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u) continue;
            uint16_t p = nodePos[nid];
            if (n->type != T2_TY_VOID && n->type != T2_TY_VOBJ) T2_EXTEND_IV(nid, p);
            if (n->op != T2_PHI) {
                for (int k = 0; k < 3; k++) T2_EXTEND_IV(n->in[k], p);
                if (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT) {
                    for (uint16_t k = 0; k < n->extraLen; k++) T2_EXTEND_IV((uint16_t)f->extraPool[n->extraOff + k], p);
                }
                if ((n->flags & T2F_DEOPT) != 0u && n->frameState != T2_NONE) {
                    for (uint16_t fsi = n->frameState; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
                        const T2FrameState *fs = &f->frameStates[fsi];
                        T2_EXTEND_IV(fs->thisValNode, p);
                        T2_EXTEND_IV(fs->closureNode, p);
                        T2_EXTEND_IV(fs->newTargetNode, p);
                        for (uint8_t k = 0; k < fs->numLiveRegs; k++) T2_EXTEND_IV(f->fsRegs[fs->liveOff + k].nodeId, p);
                    }
                    const T2FrameState *tfs = &f->frameStates[n->frameState];
                    for (uint16_t v = 0; v < tfs->numVObjs; v++) {
                        const T2FsVObj *vo = &f->fsVObjs[tfs->vobjOff + v];
                        T2_EXTEND_IV(vo->protoNodeId, p);
                        for (uint16_t s = 0; s < vo->numSlots; s++) T2_EXTEND_IV(vo->slotNodes[s], p);
                    }
                }
            }
        }
    }
    #undef T2_EXTEND_IV

    free(liveIn); free(blkUse); free(blkDef);
    *outBlkLiveOut = liveOut;

    /* Step 4: Collect intervals & compute safepoint crossings + maxSafeRoots.
     * Constants rematerialize cleanly on use (zero GP/FP register, zero spill, zero GC root!),
     * except heap-pointer T2_CONST_ANY that cross a safepoint (must stay GC-rooted across major GC). */
    T2Interval *ivs = (T2Interval *)malloc(T2_MAX_NODES * sizeof(T2Interval));
    if (!ivs) { f->fail = 1; return; }
    uint32_t nIvs = 0;
    for (uint32_t id = 0; id < f->numNodes; id++) {
        T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) != 0u || n->type == T2_TY_VOID || n->type == T2_TY_VOBJ) continue;
        if (f->assign[id].startPos == T2_NONE) continue;
        uint16_t st = f->assign[id].startPos;
        uint16_t en = f->assign[id].endPos;
        uint8_t cross = 0u;
        for (uint32_t si = 0; si < numSpPos; si++) {
            if (spPositions[si] > st && spPositions[si] < en) { cross = 1u; break; }
        }
        f->assign[id].crossesSafepoint = cross;
        if (n->op == T2_CONST_BOOL || n->op == T2_CONST_I32 || n->op == T2_CONST_F64) {
            continue;
        }
        if (n->op == T2_CONST_ANY && (t2_const_any_is_prim(n->imm64) || !cross)) {
            continue;
        }
        ivs[nIvs++] = (T2Interval){ (uint16_t)id, st, en, (uint8_t)(n->type == T2_TY_F64), cross };
    }
    qsort(ivs, nIvs, sizeof(T2Interval), t2_cmp_interval_start);

    /* Compute max live GC roots across any safepoint (plus call args + 1 extra for STORE_SLOT obj) */
    uint32_t maxGc = 2u;
    for (uint32_t si = 0; si < numSpPos; si++) {
        uint16_t sp = spPositions[si];
        uint32_t cnt = 1u;
        for (uint32_t i = 0; i < nIvs; i++) {
            if (ivs[i].startPos < sp && ivs[i].endPos > sp && t2_type_is_gc_root(f->nodes[ivs[i].nodeId].type)) {
                cnt++;
            }
        }
        if (cnt > maxGc) maxGc = cnt;
    }
    f->maxSafeRoots = maxGc;
    if (maxGc > T2_MAX_SAFE_ROOTS) { free(ivs); f->fail = 1; return; }

    /* Step 5: Poletto-Sarkar Linear Scan separately for GP and FP pools */
    uint16_t activeGp[T2_NUM_GP_TOTAL];
    uint32_t nActGp = 0;
    uint32_t freeGpMask = (1u << T2_NUM_GP_TOTAL) - 1u;

    uint16_t activeFp[T2_NUM_FP_TOTAL];
    uint32_t nActFp = 0;
    uint32_t freeFpMask = (1u << T2_NUM_FP_TOTAL) - 1u;

    f->numSpillSlots = 0u;
    f->usedCalleeGpMask = 0u;
    f->usedCalleeFpMask = 0u;

    for (uint32_t ii = 0; ii < nIvs; ii++) {
        T2Interval iv = ivs[ii];
        if (!iv.isFp) {
            /* Expire old GP intervals */
            uint32_t w = 0;
            for (uint32_t a = 0; a < nActGp; a++) {
                uint16_t aid = activeGp[a];
                if (f->assign[aid].endPos <= iv.startPos) {
                    /* Release reg index */
                    uint8_t pr = f->assign[aid].physReg;
                    for (uint32_t r = 0; r < T2_NUM_GP_TOTAL; r++) {
                        if (kT2GpRegs[r] == pr) { freeGpMask |= (1u << r); break; }
                    }
                } else {
                    activeGp[w++] = aid;
                }
            }
            nActGp = w;

            /* Pick register: non-GC values crossing safepoints prefer callee-saved (12..14) first;
             * others prefer caller-saved (0..11) first to minimize prologue saves! */
            int chosen = -1;
            int preferCallee = iv.crossesSafepoint && !t2_type_is_gc_root(f->nodes[iv.nodeId].type);
            if (preferCallee) {
                for (uint32_t r = T2_NUM_GP_CALLER; r < T2_NUM_GP_TOTAL; r++) {
                    if ((freeGpMask & (1u << r)) != 0u) { chosen = (int)r; break; }
                }
            }
            if (chosen < 0) {
                for (uint32_t r = 0; r < T2_NUM_GP_TOTAL; r++) {
                    if ((freeGpMask & (1u << r)) != 0u) { chosen = (int)r; break; }
                }
            }
            if (chosen >= 0) {
                freeGpMask &= ~(1u << chosen);
                uint8_t pr = kT2GpRegs[chosen];
                f->assign[iv.nodeId].kind = T2_LOC_GP;
                f->assign[iv.nodeId].physReg = pr;
                if (t2_is_callee_gp(pr)) f->usedCalleeGpMask |= (1u << pr);
                /* Non-GC caller-saved GP crossing safepoint gets a dedicated scratch spill slot */
                if (iv.crossesSafepoint && !t2_is_callee_gp(pr) && !t2_type_is_gc_root(f->nodes[iv.nodeId].type)) {
                    f->assign[iv.nodeId].hasSpill = 1u;
                    f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                }
                activeGp[nActGp++] = iv.nodeId;
            } else {
                /* Spill furthest-ending active GP interval (or current if furthest) */
                uint32_t bestIdx = 0;
                uint16_t maxEnd = iv.endPos;
                int spillActive = 0;
                for (uint32_t a = 0; a < nActGp; a++) {
                    if (f->assign[activeGp[a]].endPos > maxEnd) {
                        maxEnd = f->assign[activeGp[a]].endPos;
                        bestIdx = a;
                        spillActive = 1;
                    }
                }
                if (spillActive) {
                    uint16_t vic = activeGp[bestIdx];
                    uint8_t pr = f->assign[vic].physReg;
                    f->assign[vic].kind = T2_LOC_SPILL;
                    if (!f->assign[vic].hasSpill) {
                        f->assign[vic].hasSpill = 1u;
                        f->assign[vic].spillSlot = (uint16_t)f->numSpillSlots++;
                    }
                    f->assign[iv.nodeId].kind = T2_LOC_GP;
                    f->assign[iv.nodeId].physReg = pr;
                    if (iv.crossesSafepoint && !t2_is_callee_gp(pr) && !t2_type_is_gc_root(f->nodes[iv.nodeId].type)) {
                        f->assign[iv.nodeId].hasSpill = 1u;
                        f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                    }
                    activeGp[bestIdx] = iv.nodeId;
                } else {
                    f->assign[iv.nodeId].kind = T2_LOC_SPILL;
                    f->assign[iv.nodeId].hasSpill = 1u;
                    f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                }
            }
        } else {
            /* Expire old FP intervals */
            uint32_t w = 0;
            for (uint32_t a = 0; a < nActFp; a++) {
                uint16_t aid = activeFp[a];
                if (f->assign[aid].endPos <= iv.startPos) {
                    uint8_t pr = f->assign[aid].physReg;
                    for (uint32_t r = 0; r < T2_NUM_FP_TOTAL; r++) {
                        if (kT2FpRegs[r] == pr) { freeFpMask |= (1u << r); break; }
                    }
                } else {
                    activeFp[w++] = aid;
                }
            }
            nActFp = w;

            int chosen = -1;
            if (iv.crossesSafepoint) {
                for (uint32_t r = T2_NUM_FP_CALLER; r < T2_NUM_FP_TOTAL; r++) {
                    if ((freeFpMask & (1u << r)) != 0u) { chosen = (int)r; break; }
                }
            }
            if (chosen < 0) {
                for (uint32_t r = 0; r < T2_NUM_FP_TOTAL; r++) {
                    if ((freeFpMask & (1u << r)) != 0u) { chosen = (int)r; break; }
                }
            }
            if (chosen >= 0) {
                freeFpMask &= ~(1u << chosen);
                uint8_t pr = kT2FpRegs[chosen];
                f->assign[iv.nodeId].kind = T2_LOC_FP;
                f->assign[iv.nodeId].physReg = pr;
                if (t2_is_callee_fp(pr)) f->usedCalleeFpMask |= (1u << pr);
                if (iv.crossesSafepoint && !t2_is_callee_fp(pr)) {
                    f->assign[iv.nodeId].hasSpill = 1u;
                    f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                }
                activeFp[nActFp++] = iv.nodeId;
            } else {
                uint32_t bestIdx = 0;
                uint16_t maxEnd = iv.endPos;
                int spillActive = 0;
                for (uint32_t a = 0; a < nActFp; a++) {
                    if (f->assign[activeFp[a]].endPos > maxEnd) {
                        maxEnd = f->assign[activeFp[a]].endPos;
                        bestIdx = a;
                        spillActive = 1;
                    }
                }
                if (spillActive) {
                    uint16_t vic = activeFp[bestIdx];
                    uint8_t pr = f->assign[vic].physReg;
                    f->assign[vic].kind = T2_LOC_SPILL;
                    if (!f->assign[vic].hasSpill) {
                        f->assign[vic].hasSpill = 1u;
                        f->assign[vic].spillSlot = (uint16_t)f->numSpillSlots++;
                    }
                    f->assign[iv.nodeId].kind = T2_LOC_FP;
                    f->assign[iv.nodeId].physReg = pr;
                    if (iv.crossesSafepoint && !t2_is_callee_fp(pr)) {
                        f->assign[iv.nodeId].hasSpill = 1u;
                        f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                    }
                    activeFp[bestIdx] = iv.nodeId;
                } else {
                    f->assign[iv.nodeId].kind = T2_LOC_SPILL;
                    f->assign[iv.nodeId].hasSpill = 1u;
                    f->assign[iv.nodeId].spillSlot = (uint16_t)f->numSpillSlots++;
                }
            }
        }
    }
    free(ivs);
}

/* =========================================================================
 * Section 9: ARM64 Code Generation, Safepoint Rooting, Deopt Packing & Commit
 * ========================================================================= */

typedef struct {
    uint32_t srcStream; /* 0 = main, 1 = cold */
    uint32_t srcIdx;
    uint8_t  fixKind;   /* 0 = B26/BL26, 1 = BC19 */
    uint8_t  tgtKind;   /* 0 = BLK, 1 = COLD, 2 = MAIN, 3 = RET_EPIL, 4 = DEOPT_TRAMP,
                         * 5 = UNPACK_SUB, 6 = WB_SUB, 7 = PACK_ANY_SUB, 8 = PACK_F64_SUB,
                         * 9 = CALL_SUB, 10 = CTOR_SUB */
    uint32_t tgtId;
} T2Fixup;

typedef struct {
    T2Func      *f;
    ChVmState   *vm;
    const uint16_t *nodePos;
    const uint64_t *blkLiveOut;
    JitBuf       mainB;
    JitBuf       coldB;
    T2Fixup     *fixups;
    uint32_t     fixLen, fixCap;
    uint32_t     blkOff[T2_MAX_BLOCKS];
    uint32_t     retEpilMainIdx;
    uint32_t     deoptTrampColdIdx;
    uint32_t     unpackSubMainIdx;
    uint32_t     wbSubColdIdx;
    uint32_t     packAnySubMainIdx;
    uint32_t     packF64SubMainIdx;
    uint32_t     callSubMainIdx;
    uint32_t     ctorSubMainIdx;
    uint8_t      usedUnpackSub;
    uint8_t      usedWbSub;
    uint8_t      usedPackAnySub;
    uint8_t      usedPackF64Sub;
    uint8_t      usedCallSub;
    uint8_t      usedCtorSub;
    uint32_t     metaImmColdIdx; /* 4-word movz/movk placeholder for T2DeoptMeta * in deoptTramp */

    /* Stack frame layout (all offsets from sp after prologue sub) */
    uint32_t     frameBytes;
    uint32_t     scratch0Off;
    uint32_t     calleeGpOff;
    uint32_t     calleeFpOff;
    uint32_t     spillBaseOff;
    uint32_t     rootBlockOff;
    uint32_t     rootSlotsOff;
    uint32_t     maxCallArgs;

    /* Collected deopt sites -> packed into T2DeoptMeta at commit time */
    uint16_t     deoptFsIds[512];
    uint32_t     deoptStubColdIdx[512];
    uint32_t     numDeoptSites;

    int          fail;
} T2Cg;

static void cg_fix(T2Cg *cg, uint32_t srcStream, uint32_t srcIdx, uint8_t fixKind, uint8_t tgtKind, uint32_t tgtId) {
    if (cg->fail) return;
    if (cg->fixLen >= cg->fixCap) {
        uint32_t nc = cg->fixCap ? cg->fixCap * 2u : 256u;
        T2Fixup *nf = (T2Fixup *)realloc(cg->fixups, (size_t)nc * sizeof(T2Fixup));
        if (!nf) { cg->fail = 1; return; }
        cg->fixups = nf;
        cg->fixCap = nc;
    }
    cg->fixups[cg->fixLen++] = (T2Fixup){ srcStream, srcIdx, fixKind, tgtKind, tgtId };
}

/* Allocate or reuse a 2-instruction cold deopt stub for frameState `fsId` */
static uint32_t cg_get_deopt_stub(T2Cg *cg, uint16_t fsId) {
    for (uint32_t i = 0; i < cg->numDeoptSites; i++) {
        if (cg->deoptFsIds[i] == fsId) return cg->deoptStubColdIdx[i];
    }
    if (cg->numDeoptSites >= 512u) { cg->fail = 1; return 0u; }
    uint32_t did = cg->numDeoptSites++;
    cg->deoptFsIds[did] = fsId;
    uint32_t cIdx = cg->coldB.len;
    cg->deoptStubColdIdx[did] = cIdx;
    e_imm32(&cg->coldB, 16, did);
    uint32_t br = e_b_raw(&cg->coldB, 0);
    cg_fix(cg, 1u, br, 0u, 4u, 0u); /* B26 -> TGT_DEOPT_TRAMP */
    return cIdx;
}

static inline void cg_branch_deopt(T2Cg *cg, JitBuf *b, uint8_t stream, uint32_t brIdx, uint16_t fsId) {
    (void)b;
    uint32_t stub = cg_get_deopt_stub(cg, fsId);
    cg_fix(cg, stream, brIdx, 1u, 1u, stub);
}

/* Load an SSA value into a GP register `dstReg` (or return its physical reg if already in GP) */
static uint32_t cg_read_gp(const T2Cg *cg, JitBuf *b, uint16_t nid, uint32_t scratchReg) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    if (ra->kind == T2_LOC_GP) return ra->physReg;
    if (ra->kind == T2_LOC_SPILL) {
        e_ldr64(b, scratchReg, R_SP, cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u);
        return scratchReg;
    }
    /* Constant rematerialization (T2_LOC_NONE): zero register & zero GC root overhead! */
    const T2Node *n = &cg->f->nodes[nid];
    if (n->op == T2_CONST_ANY) {
        if (n->imm64 == CH_ETAG_UNDEFINED) return R_UNDEF;
        e_imm64(b, scratchReg, n->imm64);
        return scratchReg;
    }
    if (n->op == T2_CONST_I32 || n->op == T2_CONST_BOOL) { e_imm32(b, scratchReg, n->imm0); return scratchReg; }
    e_mov64(b, scratchReg, R_UNDEF);
    return scratchReg;
}

static uint32_t cg_read_fp(const T2Cg *cg, JitBuf *b, uint16_t nid, uint32_t scratchD) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    if (ra->kind == T2_LOC_FP) return ra->physReg;
    if (ra->kind == T2_LOC_SPILL) {
        e_ldrd(b, scratchD, R_SP, cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u);
        return scratchD;
    }
    const T2Node *n = &cg->f->nodes[nid];
    if (n->op == T2_CONST_F64) {
        if (n->imm64 == 0u) {
            e_fmov_d_x(b, scratchD, R_ZR);
        } else {
            e_imm64(b, 9, n->imm64);
            e_fmov_d_x(b, scratchD, 9);
        }
        return scratchD;
    }
    e_fmov_d_x(b, scratchD, R_ZR);
    return scratchD;
}

static uint32_t cg_dst_gp(const T2Cg *cg, uint16_t nid, uint32_t scratchReg) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    return (ra->kind == T2_LOC_GP) ? ra->physReg : scratchReg;
}

static uint32_t cg_dst_fp(const T2Cg *cg, uint16_t nid, uint32_t scratchD) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    return (ra->kind == T2_LOC_FP) ? ra->physReg : scratchD;
}

static void cg_finish_gp(const T2Cg *cg, JitBuf *b, uint16_t nid, uint32_t regUsed) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    if (ra->kind == T2_LOC_GP) {
        if (regUsed != ra->physReg) e_mov64(b, ra->physReg, regUsed);
    } else if (ra->kind == T2_LOC_SPILL) {
        e_str64(b, regUsed, R_SP, cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u);
    }
}

static void cg_finish_fp(const T2Cg *cg, JitBuf *b, uint16_t nid, uint32_t dUsed) {
    const T2RegAssign *ra = &cg->f->assign[nid];
    if (ra->kind == T2_LOC_FP) {
        if (dUsed != ra->physReg) e_fmov_d_d(b, ra->physReg, dUsed);
    } else if (ra->kind == T2_LOC_SPILL) {
        e_strd(b, dUsed, R_SP, cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u);
    }
}

/* Box any SSA value (ANY / F64 / I32 / BOOL / OBJ32) into GP `dstReg` as 64-bit NaN-boxed JSValue */
static void cg_load_as_any(const T2Cg *cg, JitBuf *b, uint16_t nid, uint32_t dstReg) {
    uint8_t ty = cg->f->nodes[nid].type;
    if (ty == T2_TY_ANY) {
        uint32_t r = cg_read_gp(cg, b, nid, dstReg);
        if (r != dstReg) e_mov64(b, dstReg, r);
    } else if (ty == T2_TY_OBJ32) {
        uint32_t r = cg_read_gp(cg, b, nid, dstReg);
        e_mov32(b, dstReg, r);
        e_movk64(b, dstReg, 0xFFFEu, 3);
    } else if (ty == T2_TY_F64) {
        uint32_t d = cg_read_fp(cg, b, nid, 0u);
        e_fmov_x_d(b, dstReg, d);
    } else if (ty == T2_TY_I32) {
        uint32_t r = cg_read_gp(cg, b, nid, dstReg);
        e_scvtf_d_w(b, 0u, r);
        e_fmov_x_d(b, dstReg, 0u);
    } else if (ty == T2_TY_BOOL) {
        uint32_t r = cg_read_gp(cg, b, nid, dstReg);
        e_imm64(b, 17, CH_ETAG_FALSE);
        e_and32_mask_bits(b, dstReg, r, 1u);
        e_orr64_reg(b, dstReg, 17, dstReg);
    } else {
        e_mov64(b, dstReg, R_UNDEF);
    }
}

/* Safepoint state capturing live GC roots + live caller-saved non-GC regs across a call */
typedef struct {
    uint16_t gcNodes[T2_MAX_SAFE_ROOTS];
    uint32_t nGc;
    uint32_t totalRootSlots; /* nGc + extraCallArgs + extraObjRoot */
    uint16_t nonGcNodes[64];
    uint32_t nNonGc;
} T2SafeSave;

static void cg_safepoint_collect(const T2Cg *cg, uint16_t spNodeId, T2SafeSave *ss) {
    ss->nGc = 0;
    ss->nNonGc = 0;
    ss->totalRootSlots = 0;
    uint16_t sp = cg->nodePos[spNodeId];
    if (sp == T2_NONE) return;
    const T2Func *f = cg->f;
    uint16_t b = f->nodes[spNodeId].block;
    if (cg->blkLiveOut != NULL && b < f->numBlocks) {
        /* Exact CFG liveness strictly AFTER spNodeId in block b!
         * Eliminates saving/restoring dead variables from sibling branches (e.g. tail calls!). */
        uint32_t nWords = (f->numNodes + 63u) / 64u;
        if (nWords == 0u) nWords = 1u;
        uint64_t live[T2_BITSET_WORDS];
        memcpy(live, &cg->blkLiveOut[(size_t)b * T2_BITSET_WORDS], (size_t)nWords * sizeof(uint64_t));
        for (uint16_t cur = f->blocks[b].tail; cur != T2_NONE && cur != spNodeId; cur = f->nodes[cur].prevInBlock) {
            const T2Node *cn = &f->nodes[cur];
            if ((cn->flags & T2F_DEAD) != 0u) continue;
            if (cur < T2_MAX_NODES) live[cur >> 6] &= ~(UINT64_C(1) << (cur & 63u));
            if (cn->op != T2_PHI) {
                for (int k = 0; k < 3; k++) {
                    uint16_t u = cn->in[k];
                    if (u != T2_NONE && u < f->numNodes) bs_set(live, u);
                }
                if (cn->op == T2_CALL || cn->op == T2_CALL_METHOD || cn->op == T2_CONSTRUCT) {
                    for (uint16_t k = 0; k < cn->extraLen; k++) {
                        uint16_t u = (uint16_t)f->extraPool[cn->extraOff + k];
                        if (u != T2_NONE && u < f->numNodes) bs_set(live, u);
                    }
                }
                if ((cn->flags & T2F_DEOPT) != 0u && cn->frameState != T2_NONE) {
                    for (uint16_t fsi = cn->frameState; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
                        const T2FrameState *fs = &f->frameStates[fsi];
                        if (fs->thisValNode != T2_NONE) bs_set(live, fs->thisValNode);
                        if (fs->closureNode != T2_NONE) bs_set(live, fs->closureNode);
                        if (fs->newTargetNode != T2_NONE) bs_set(live, fs->newTargetNode);
                        for (uint8_t k = 0; k < fs->numLiveRegs; k++) {
                            uint16_t u = f->fsRegs[fs->liveOff + k].nodeId;
                            if (u != T2_NONE) bs_set(live, u);
                        }
                    }
                    const T2FrameState *tfs = &f->frameStates[cn->frameState];
                    for (uint16_t v = 0; v < tfs->numVObjs; v++) {
                        const T2FsVObj *vo = &f->fsVObjs[tfs->vobjOff + v];
                        if (vo->protoNodeId != T2_NONE) bs_set(live, vo->protoNodeId);
                        for (uint16_t s = 0; s < vo->numSlots; s++) {
                            if (vo->slotNodes[s] != T2_NONE) bs_set(live, vo->slotNodes[s]);
                        }
                    }
                }
            }
        }
        if (spNodeId < T2_MAX_NODES) live[spNodeId >> 6] &= ~(UINT64_C(1) << (spNodeId & 63u));
        for (uint32_t w = 0; w < nWords; w++) {
            uint64_t m = live[w];
            while (m != 0u) {
                uint32_t bit = (uint32_t)__builtin_ctzll(m);
                m &= m - 1u;
                uint32_t id = w * 64u + bit;
                if (id >= f->numNodes || (f->nodes[id].flags & T2F_DEAD) != 0u) continue;
                const T2RegAssign *ra = &f->assign[id];
                if (ra->kind == T2_LOC_NONE || ra->kind == T2_LOC_VOBJ) continue;
                uint8_t ty = f->nodes[id].type;
                if (t2_type_is_gc_root(ty)) {
                    if (ss->nGc < T2_MAX_SAFE_ROOTS) ss->gcNodes[ss->nGc++] = (uint16_t)id;
                } else if (ra->kind == T2_LOC_GP && !t2_is_callee_gp(ra->physReg)) {
                    if (ss->nNonGc < 64u) ss->nonGcNodes[ss->nNonGc++] = (uint16_t)id;
                } else if (ra->kind == T2_LOC_FP && !t2_is_callee_fp(ra->physReg)) {
                    if (ss->nNonGc < 64u) ss->nonGcNodes[ss->nNonGc++] = (uint16_t)id;
                }
            }
        }
        return;
    }
    for (uint32_t id = 0; id < f->numNodes; id++) {
        if (id == spNodeId || (f->nodes[id].flags & T2F_DEAD) != 0u) continue;
        const T2RegAssign *ra = &f->assign[id];
        if (ra->kind == T2_LOC_NONE || ra->kind == T2_LOC_VOBJ) continue;
        if (!(ra->startPos < sp && ra->endPos > sp)) continue;
        uint8_t ty = f->nodes[id].type;
        if (t2_type_is_gc_root(ty)) {
            if (ss->nGc < T2_MAX_SAFE_ROOTS) ss->gcNodes[ss->nGc++] = (uint16_t)id;
        } else if (ra->kind == T2_LOC_GP && !t2_is_callee_gp(ra->physReg)) {
            if (ss->nNonGc < 64u) ss->nonGcNodes[ss->nNonGc++] = (uint16_t)id;
        } else if (ra->kind == T2_LOC_FP && !t2_is_callee_fp(ra->physReg)) {
            if (ss->nNonGc < 64u) ss->nonGcNodes[ss->nNonGc++] = (uint16_t)id;
        }
    }
}

/* Save live values before a GC-capable call.
 * extraRootCount slots immediately after gcNodes[] are included in ChRootBlock.count
 * (caller writes call args or extra obj root into [sp, rootSlotsOff + (nGc + k)*8] first!). */
static void cg_safepoint_save(const T2Cg *cg, JitBuf *b, T2SafeSave *ss, uint32_t extraRootCount) {
    /* 1. Spill live caller-saved non-GC regs */
    for (uint32_t i = 0; i < ss->nNonGc; i++) {
        uint16_t id = ss->nonGcNodes[i];
        const T2RegAssign *ra = &cg->f->assign[id];
        uint32_t off = cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u;
        if (ra->kind == T2_LOC_FP) e_strd(b, ra->physReg, R_SP, off);
        else e_str64(b, ra->physReg, R_SP, off);
    }
    /* 2. Copy live GC roots into contiguous rootSlots[0 .. nGc-1] */
    for (uint32_t i = 0; i < ss->nGc; i++) {
        uint16_t id = ss->gcNodes[i];
        cg_load_as_any(cg, b, id, 9u);
        e_str64(b, 9u, R_SP, cg->rootSlotsOff + i * 8u);
    }
    ss->totalRootSlots = ss->nGc + extraRootCount;
    if (ss->totalRootSlots > 0u) {
        /* Link ChRootBlock at [sp, rootBlockOff] */
        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, cRootChain));
        e_str64(b, 9u, R_SP, cg->rootBlockOff + (uint32_t)offsetof(ChRootBlock, prev));
        e_add64_imm(b, 9u, R_SP, cg->rootSlotsOff);
        e_str64(b, 9u, R_SP, cg->rootBlockOff + (uint32_t)offsetof(ChRootBlock, vals));
        e_imm32(b, 9u, ss->totalRootSlots); /* zero-extends high 32 bits (pad = 0) */
        e_str64(b, 9u, R_SP, cg->rootBlockOff + (uint32_t)offsetof(ChRootBlock, count));
        e_add64_imm(b, 9u, R_SP, cg->rootBlockOff);
        e_str64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, cRootChain));
    }
}

/* Unlink ChRootBlock and reload R_CAGE immediately after call (preserves w0 status & x1/scratch!). */
static void cg_safepoint_unlink(const T2Cg *cg, JitBuf *b, const T2SafeSave *ss) {
    if (ss->totalRootSlots > 0u) {
        e_ldr64(b, 9u, R_SP, cg->rootBlockOff + (uint32_t)offsetof(ChRootBlock, prev));
        e_str64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, cRootChain));
    }
    e_ldr64(b, R_CAGE, R_VM, (uint32_t)offsetof(ChVmState, cageBase));
}

/* Restore live GC roots + live caller-saved non-GC regs after status check succeeded! */
static void cg_safepoint_restore(const T2Cg *cg, JitBuf *b, const T2SafeSave *ss) {
    for (uint32_t i = 0; i < ss->nGc; i++) {
        uint16_t id = ss->gcNodes[i];
        const T2RegAssign *ra = &cg->f->assign[id];
        uint32_t rOff = cg->rootSlotsOff + i * 8u;
        int isObj = (cg->f->nodes[id].type == T2_TY_OBJ32);
        if (ra->kind == T2_LOC_GP) {
            if (isObj) e_ldr32(b, ra->physReg, R_SP, rOff);
            else e_ldr64(b, ra->physReg, R_SP, rOff);
        } else if (ra->kind == T2_LOC_SPILL) {
            if (isObj) e_ldr32(b, 9u, R_SP, rOff);
            else e_ldr64(b, 9u, R_SP, rOff);
            e_str64(b, 9u, R_SP, cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u);
        }
    }
    for (uint32_t i = 0; i < ss->nNonGc; i++) {
        uint16_t id = ss->nonGcNodes[i];
        const T2RegAssign *ra = &cg->f->assign[id];
        uint32_t off = cg->spillBaseOff + (uint32_t)ra->spillSlot * 8u;
        if (ra->kind == T2_LOC_FP) e_ldrd(b, ra->physReg, R_SP, off);
        else e_ldr64(b, ra->physReg, R_SP, off);
    }
}

static void cg_check_status(T2Cg *cg, JitBuf *b, uint8_t stream) {
    uint32_t brOk = e_cbz32_raw(b, 0u, 0);
    uint32_t brErr = e_b_raw(b, 0);
    cg_fix(cg, stream, brErr, 0u, 3u, 0u); /* B26 -> TGT_RET_EPIL */
    patch_b19_local(b, brOk, b->len);
}

/* Full AAPCS64 caller-saved GP + FP spill/restore for rare cold non-GC helper calls */
static void cg_save_cold_caller_regs(JitBuf *b) {
    /* 16 GP regs (x0..x15 = 128B) + 24 caller-saved FP regs (d0..d7, d16..d31 = 192B) = 320B */
    e_sub64_imm(b, R_SP, R_SP, 320u);
    for (uint32_t r = 0; r < 16u; r += 2u) e_stp_off(b, r, r + 1u, R_SP, (int32_t)(r * 8u));
    for (uint32_t d = 0; d < 8u; d += 2u) e_stpd_off(b, d, d + 1u, R_SP, (int32_t)(128u + d * 8u));
    for (uint32_t d = 16u; d < 32u; d += 2u) e_stpd_off(b, d, d + 1u, R_SP, (int32_t)(192u + (d - 16u) * 8u));
}

static void cg_restore_cold_caller_regs(JitBuf *b, int keepX0) {
    for (uint32_t d = 16u; d < 32u; d += 2u) e_ldpd_off(b, d, d + 1u, R_SP, (int32_t)(192u + (d - 16u) * 8u));
    for (uint32_t d = 0; d < 8u; d += 2u) e_ldpd_off(b, d, d + 1u, R_SP, (int32_t)(128u + d * 8u));
    for (uint32_t r = 2u; r < 16u; r += 2u) e_ldp_off(b, r, r + 1u, R_SP, (int32_t)(r * 8u));
    if (keepX0) e_ldr64(b, 1u, R_SP, 8u);
    else e_ldp_off(b, 0u, 1u, R_SP, 0);
    e_add64_imm(b, R_SP, R_SP, 320u);
}

/* Compact SmallValue unpack: w0 (sv) -> x0 (JSValue). Inlines OBJECT + SMI (13 insns),
 * calls shared per-function unpackSubMainIdx for boxed double / imm / string / closure / rare.
 * Clobbers x9, x16, d0, x30. Preserves ALL allocated GP & FP regs! */
static void cg_unpack_sv_x0(T2Cg *cg, JitBuf *b, uint8_t stream) {
    e_and32_7(b, 9u, 0u);
    /* 1. CH_STAG_OBJECT (0) */
    uint32_t brNotObj = e_cbnz32_raw(b, 9u, 0);
    e_mov32(b, 0u, 0u);
    e_movk64(b, 0u, 0xFFFEu, 3);
    uint32_t brDoneObj = e_b_raw(b, 0);

    /* 2. CH_STAG_SMI (3) */
    patch_b19_local(b, brNotObj, b->len);
    e_cmp32_imm(b, 9u, CH_STAG_SMI);
    uint32_t brTail = e_bcond_raw(b, A64_NE, 0);
    e_asr32(b, 0u, 0u, 3);
    e_scvtf_d_w(b, 0u, 0u);
    e_fmov_x_d(b, 0u, 0u);
    uint32_t brDoneSmi = e_b_raw(b, 0);

    /* 3. Tail subroutine (BOXED_DOUBLE, IMMEDIATE, STRING/CLOSURE/CELL, rare C fallback) */
    patch_b19_local(b, brTail, b->len);
    cg->usedUnpackSub = 1u;
    cg_fix(cg, stream, e_bl_raw(b, 0), 0u, 5u, 0u);

    uint32_t done = b->len;
    patch_b26_local(b, brDoneObj, done);
    patch_b26_local(b, brDoneSmi, done);
}

static void cg_emit_shared_subroutines(T2Cg *cg) {
    JitBuf *b = &cg->mainB;
    JitBuf *cb = &cg->coldB;

    /* 1. Shared SmallValue unpack tail subroutine (w0 = sv, w9 = sv&7 -> x0 = JSValue) */
    if (cg->usedUnpackSub) {
        uint32_t rareCold = cb->len;
        e_stp_pre(cb, 29, 30, R_SP, -16);
        cg_save_cold_caller_regs(cb);
        e_mov32(cb, 1u, 0u);
        e_mov64(cb, 0u, R_CAGE);
        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, unpackSv));
        e_blr(cb, 16u);
        cg_restore_cold_caller_regs(cb, 1);
        e_ldp_post(cb, 29, 30, R_SP, 16);
        e_ret(cb);

        cg->unpackSubMainIdx = b->len;
        e_cmp32_imm(b, 9u, CH_STAG_BOXED_DOUBLE);
        uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
        e_and32_not7(b, 9u, 0u);
        e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
        e_ldr64(b, 0u, 9u, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        e_ret(b);

        patch_b19_local(b, brNotBox, b->len);
        e_cmp32_imm(b, 9u, CH_STAG_IMMEDIATE);
        uint32_t brNotImm = e_bcond_raw(b, A64_NE, 0);
        e_lsr32(b, 9u, 0u, 3);
        e_sub32_imm(b, 9u, 9u, 1);
        e_cmp32_imm(b, 9u, 4);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, rareCold);
        e_add32_imm(b, 9u, 9u, 8);
        e_ldr64_idx(b, 0u, R_HELPERS, 9u);
        e_ret(b);

        patch_b19_local(b, brNotImm, b->len);
        e_cmp32_imm(b, 9u, CH_STAG_HOST_CAP);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, rareCold);
        e_and32_not7(b, 0u, 0u);
        e_ldr64_idx(b, 9u, R_HELPERS, 9u);
        e_orr64_reg(b, 0u, 0u, 9u);
        e_ret(b);
    }

    /* 2. Shared generational write-barrier fast path in mainB (rare remBuf-full call in coldB!)
     *    Input: x16 = objPtr, w0 = objOff, w10 = sv, w9 = header.flags.
     *    Preserves x16, w0, w10 and ALL allocatable GP & FP regs! Clobbers x1, x9, x17. */
    if (cg->usedWbSub) {
        /* Rare remBuf-full slow path in coldB */
        uint32_t slowWb = cb->len;
        e_stp_pre(cb, 16, 30, R_SP, -16);
        cg_save_cold_caller_regs(cb);
        e_mov32(cb, 1u, 0u);
        e_mov32(cb, 2u, 10u);
        e_mov64(cb, 0u, R_VM);
        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, writeBarrier));
        e_blr(cb, 16u);
        cg_restore_cold_caller_regs(cb, 0);
        e_ldp_post(cb, 16, 30, R_SP, 16);
        e_ret(cb);

        /* Fast path in mainB (same iTLB page as hot loop!) */
        cg->wbSubColdIdx = b->len;
        e_tst32_0x04(b, 9u); /* CH_FLAG_REMEMBERED */
        uint32_t brSkip0 = e_bcond_raw(b, A64_NE, 0);
        e_and32_7(b, 1u, 10u);
        e_cmp32_imm(b, 1u, CH_STAG_SMI);
        uint32_t brSkip1 = e_bcond_raw(b, A64_EQ, 0);
        e_cmp32_imm(b, 1u, CH_STAG_IMMEDIATE);
        uint32_t brSkip2 = e_bcond_raw(b, A64_EQ, 0);
        e_cmp32_imm(b, 1u, CH_STAG_HOST_CAP);
        uint32_t brSkip3 = e_bcond_raw(b, A64_EQ, 0);
        e_and32_not7(b, 1u, 10u);
        uint32_t brSkip4 = e_cbz32_raw(b, 1u, 0);
        e_ldr32(b, 17u, R_VM, (uint32_t)offsetof(ChVmState, barrierLimit));
        e_cmp32(b, 1u, 17u);
        uint32_t brSkip5 = e_bcond_raw(b, A64_HS, 0);

        e_ldr32(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_ldr32(b, 17u, R_VM, (uint32_t)offsetof(ChVmState, remCap));
        e_cmp32(b, 1u, 17u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, slowWb);
        e_ldr64(b, 17u, R_VM, (uint32_t)offsetof(ChVmState, remBuf));
        cg_fix(cg, 0u, e_cbz64_raw(b, 17u, 0), 1u, 1u, slowWb);
        e_add64_lsl2(b, 17u, 17u, 1u);
        e_add32_imm(b, 1u, 1u, 1u);
        e_str32(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, remCount));
        e_str32(b, 0u, 17u, 0u);
        e_orr32_4(b, 9u, 9u);
        e_str8(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, flags));
        e_ret(b);

        uint32_t skipIdx = b->len;
        patch_b19_local(b, brSkip0, skipIdx);
        patch_b19_local(b, brSkip1, skipIdx);
        patch_b19_local(b, brSkip2, skipIdx);
        patch_b19_local(b, brSkip3, skipIdx);
        patch_b19_local(b, brSkip4, skipIdx);
        patch_b19_local(b, brSkip5, skipIdx);
        e_ret(b);
    }

    /* 3. Shared F64 SmallValue packer (d0 -> w10 = sv, w9 = 0 ok / 1 need coldBox with x1 = double bits)
     *    Preserves w0 and all allocatable GP/FP regs! */
    if (cg->usedPackF64Sub) {
        cg->packF64SubMainIdx = b->len;
        e_fjcvtzs(b, 9u, 0u);
        uint32_t brNonInt = e_bcond_raw(b, A64_NE, 0);
        e_lsl32(b, 10u, 9u, 3u);
        e_asr32(b, 16u, 10u, 3u);
        e_cmp32(b, 9u, 16u);
        uint32_t brRange = e_bcond_raw(b, A64_NE, 0);
        e_orr32_3(b, 10u, 10u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        uint32_t boxStart = b->len;
        patch_b19_local(b, brNonInt, boxStart);
        patch_b19_local(b, brRange, boxStart);
        e_fmov_x_d(b, 1u, 0u);
        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
        uint32_t brNeed1 = e_cbnz32_raw(b, 9u, 0);
        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add32_imm(b, 9u, 10u, (uint32_t)sizeof(ChBoxedDoubleCell));
        e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
        e_cmp32(b, 9u, 16u);
        uint32_t brNeed2 = e_bcond_raw(b, A64_HI, 0);
        e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
        e_ldr8(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
        e_lsl32(b, 16u, 16u, 8u);
        e_orr32_1(b, 16u, 16u); /* CH_CELL_BOXED_DOUBLE == 1 */
        e_str64(b, 16u, 9u, 0u);
        e_strd(b, 0u, 9u, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        e_orr32_2(b, 10u, 10u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        uint32_t needBox = b->len;
        patch_b19_local(b, brNeed1, needBox);
        patch_b19_local(b, brNeed2, needBox);
        e_movz32(b, 9u, 1u, 0);
        e_ret(b);
    }

    /* 4. Shared ANY SmallValue packer (x1 = JSValue -> w10 = sv, w9 = 0 ok / 1 need coldBox with x1 = double bits)
     *    Preserves w0, x1 and all allocatable GP/FP regs! */
    if (cg->usedPackAnySub) {
        cg->packAnySubMainIdx = b->len;
        e_cmp64(b, 1u, R_TAGBASE);
        uint32_t brNotNum = e_bcond_raw(b, A64_HS, 0);
        e_fmov_d_x(b, 0u, 1u);
        e_fjcvtzs(b, 9u, 0u);
        uint32_t brNonInt = e_bcond_raw(b, A64_NE, 0);
        e_lsl32(b, 10u, 9u, 3u);
        e_asr32(b, 16u, 10u, 3u);
        e_cmp32(b, 9u, 16u);
        uint32_t brRange = e_bcond_raw(b, A64_NE, 0);
        e_orr32_3(b, 10u, 10u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        uint32_t boxBlk = b->len;
        patch_b19_local(b, brNonInt, boxBlk);
        patch_b19_local(b, brRange, boxBlk);
        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
        uint32_t brNeed1 = e_cbnz32_raw(b, 9u, 0);
        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add32_imm(b, 9u, 10u, (uint32_t)sizeof(ChBoxedDoubleCell));
        e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
        e_cmp32(b, 9u, 16u);
        uint32_t brNeed2 = e_bcond_raw(b, A64_HI, 0);
        e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
        e_ldr8(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
        e_lsl32(b, 16u, 16u, 8u);
        e_orr32_1(b, 16u, 16u);
        e_str64(b, 16u, 9u, 0u);
        e_str64(b, 1u, 9u, (uint32_t)offsetof(ChBoxedDoubleCell, value));
        e_orr32_2(b, 10u, 10u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        uint32_t needBox = b->len;
        patch_b19_local(b, brNeed1, needBox);
        patch_b19_local(b, brNeed2, needBox);
        e_movz32(b, 9u, 1u, 0);
        e_ret(b);

        /* Tagged pointer / immediate (objects & closures first for hot OOP / CPS upvalues!) */
        patch_b19_local(b, brNotNum, b->len);
        e_lsr64(b, 9u, 1u, 48u);
        e_cmp32_val(b, 9u, 0xFFFEu, 16u);
        uint32_t brNotObj = e_bcond_raw(b, A64_NE, 0);
        e_mov32(b, 10u, 1u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotObj, b->len);
        e_cmp32_val(b, 9u, 0xFFFDu, 16u);
        uint32_t brNotCl = e_bcond_raw(b, A64_NE, 0);
        e_orr32_4(b, 10u, 1u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotCl, b->len);
        e_imm64(b, 16u, CH_ETAG_NULL);
        e_cmp64(b, 1u, 16u);
        uint32_t brNotNull = e_bcond_raw(b, A64_NE, 0);
        e_movz32(b, 10u, CH_SV_NULL, 0);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotNull, b->len);
        e_cmp64(b, 1u, R_UNDEF);
        uint32_t brNotUndef = e_bcond_raw(b, A64_NE, 0);
        e_movz32(b, 10u, CH_SV_UNDEFINED, 0);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotUndef, b->len);
        e_cmp32_val(b, 9u, 0xFFFCu, 16u);
        uint32_t brNotStr = e_bcond_raw(b, A64_NE, 0);
        e_orr32_1(b, 10u, 1u);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotStr, b->len);
        e_cmp32_val(b, 9u, 0xFFFFu, 16u);
        uint32_t brNotCell = e_bcond_raw(b, A64_NE, 0);
        e_add32_imm(b, 10u, 1u, CH_STAG_CELL);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotCell, b->len);
        e_imm64(b, 16u, CH_ETAG_FALSE);
        e_cmp64(b, 1u, 16u);
        uint32_t brNotFalse = e_bcond_raw(b, A64_NE, 0);
        e_movz32(b, 10u, CH_SV_FALSE, 0);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotFalse, b->len);
        e_imm64(b, 16u, CH_ETAG_TRUE);
        e_cmp64(b, 1u, 16u);
        uint32_t brNotTrue = e_bcond_raw(b, A64_NE, 0);
        e_movz32(b, 10u, CH_SV_TRUE, 0);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotTrue, b->len);
        e_lsr64(b, 9u, 1u, 47u);
        e_cmp32_val(b, 9u, (uint32_t)(CH_ETAG_HOST_CAP >> 47), 16u);
        uint32_t brNotCap = e_bcond_raw(b, A64_NE, 0);
        e_lsl32(b, 10u, 1u, 3u);
        e_add32_imm(b, 10u, 10u, CH_STAG_HOST_CAP);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);

        patch_b19_local(b, brNotCap, b->len);
        e_movz32(b, 10u, CH_SV_EMPTY, 0);
        e_movz32(b, 9u, 0u, 0);
        e_ret(b);
    }

    /* 5. Shared fast JIT-to-JIT T2_CALL subroutine (x5 = &[callee, thisVal, arg0..], w6 = argc).
     *    Called inside a safepoint (all live GP/FP regs already saved/rooted).
     *    Returns w0 = status, stores retVal at [sp, #cg->scratch0Off]. */
    if (cg->usedCallSub) {
        const uint32_t callerNumRegs = cg->vm->funcs[cg->f->rootFnId].numRegs;
        const uint32_t callerBytes = callerNumRegs * 8u;

        /* Cold fallback in coldB (entered with sp shifted by -16 from stp x5, x30) */
        uint32_t coldCall = cb->len;
        e_mov64(cb, 0u, R_VM);
        e_mov64(cb, 1u, R_FP);
        e_imm32(cb, 2u, callerNumRegs);
        e_ldr64(cb, 3u, 5u, 0u);  /* callee */
        e_ldr64(cb, 4u, 5u, 8u);  /* thisVal */
        e_add64_imm(cb, 5u, 5u, 16u); /* argsPtr */
        /* w6 already holds argc */
        e_add64_imm(cb, 7u, R_SP, 16u + cg->scratch0Off);
        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, call));
        e_blr(cb, 16u);
        e_ldp_post(cb, 5u, 30u, R_SP, 16);
        e_ret(cb);

        cg->callSubMainIdx = b->len;
        e_stp_pre(b, 5u, 30u, R_SP, -16);
        e_ldr64(b, 0u, 5u, 0u); /* callee */
        e_lsr64(b, 9u, 0u, 48u);
        e_cmp32_val(b, 9u, 0xFFFDu, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCall);
        e_mov32(b, 2u, 0u); /* clOff */
        cg_fix(cg, 0u, e_cbz32_raw(b, 2u, 0), 1u, 1u, coldCall);
        e_add64_uxtw(b, 10u, R_CAGE, 2u, 0);
        e_ldr8(b, 9u, 10u, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x40(b, 9u); /* CH_FLAG_CLASS_CTOR */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCall);
        e_ldr32(b, 3u, 10u, (uint32_t)offsetof(ChCellHeader, extra)); /* fnId */
        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
        e_cmp32(b, 3u, 9u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCall);
        /* cfm = vm->funcs + fnId * 96 */
        e_ldr64(b, 11u, R_VM, (uint32_t)offsetof(ChVmState, funcs));
        e_add64_lsl1(b, 12u, 3u, 3u);
        jb_emit(b, 0x8B000000u | (5u << 10) | (12u << 16) | (11u << 5) | 11u);
        e_ldr16(b, 9u, 11u, (uint32_t)offsetof(ChFuncMeta, pad1));
        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, padFast));
        e_cmp32(b, 9u, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCall);
        e_ldr8(b, 9u, 11u, (uint32_t)offsetof(ChFuncMeta, pad0));
        e_tst32_0x80(b, 9u); /* CH_FUNC_FLAG_JIT */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldCall);
        e_ldr64(b, 16u, 11u, (uint32_t)offsetof(ChFuncMeta, aotFn));
        cg_fix(cg, 0u, e_cbz64_raw(b, 16u, 0), 1u, 1u, coldCall);
        e_ldr32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_cmp32_imm(b, 14u, CH_AOT_MAX_DEPTH);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCall);
        e_add64_imm(b, 12u, R_FP, (uint32_t)sizeof(ChCallFrame));
        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
        e_cmp64(b, 12u, 9u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCall);
        e_ldr16(b, 4u, 11u, (uint32_t)offsetof(ChFuncMeta, numRegs));
        if (callerBytes <= 0xFFFu) e_add64_imm(b, 13u, R_REGS, callerBytes);
        else { e_imm32(b, 13u, callerBytes); e_add64_reg(b, 13u, R_REGS, 13u); }
        e_add64_uxtw(b, 9u, 13u, 4u, 3);
        e_ldr64(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
        e_cmp64(b, 9u, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldCall);
        e_cmp32(b, 4u, 6u); /* numRegs >= argc */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_LO, 0), 1u, 1u, coldCall);

        /* x7 = &rootSlots[baseSlot + 2] (GC-rooted args buffer that NEVER aliases newRegs -> unlocks Tier-1 virtArgsActive!) */
        e_add64_imm(b, 7u, 5u, 16u);
        uint32_t brNoArgs = e_cbz32_raw(b, 6u, 0);
        e_movz32(b, 9u, 0u, 0);
        uint32_t argLoop = b->len;
        e_ldr64_idx(b, 10u, 7u, 9u);
        e_str64_idx(b, 10u, 13u, 9u);
        e_add32_imm(b, 9u, 9u, 1u);
        e_cmp32(b, 9u, 6u);
        e_bcond_raw(b, A64_LO, (int32_t)argLoop - (int32_t)b->len);
        patch_b19_local(b, brNoArgs, b->len);

        /* Tier-2-to-Tier-2 zero-undefined-fill fast path via CH_FRAME_LIVE_MASK_FLAG! */
        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, jitState));
        uint32_t brFull0 = e_cbz64_raw(b, 9u, 0);
        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChJitState, hotnessCap));
        e_cmp32(b, 3u, 10u);
        uint32_t brFull1 = e_bcond_raw(b, A64_HS, 0);
        e_ldr64(b, 9u, 9u, (uint32_t)offsetof(ChJitState, t2State));
        uint32_t brFull2 = e_cbz64_raw(b, 9u, 0);
        e_ldr8_idx(b, 10u, 9u, 3u);
        e_cmp32_imm(b, 10u, CH_T2_STATE_ACTIVE);
        uint32_t brFull3 = e_bcond_raw(b, A64_NE, 0);
        e_ldr16(b, 10u, 11u, (uint32_t)offsetof(ChFuncMeta, numParams));
        e_cmp32_imm(b, 10u, 30u);
        uint32_t brFull4 = e_bcond_raw(b, A64_HI, 0);
        e_cmp32_imm(b, 6u, 30u);
        uint32_t brFull5 = e_bcond_raw(b, A64_HI, 0);
        /* Only fill [argc .. numParams-1] with UNDEF (0 iterations when argc >= numParams) */
        e_mov32(b, 9u, 6u);
        e_cmp32(b, 9u, 10u);
        uint32_t brPFSkip = e_bcond_raw(b, A64_HS, 0);
        uint32_t pLoop = b->len;
        e_str64_idx(b, R_UNDEF, 13u, 9u);
        e_add32_imm(b, 9u, 9u, 1u);
        e_cmp32(b, 9u, 10u);
        e_bcond_raw(b, A64_LO, (int32_t)pLoop - (int32_t)b->len);
        patch_b19_local(b, brPFSkip, b->len);
        /* w9 = max(argc, numParams) <= 30; w15 = CH_FRAME_LIVE_MASK_FLAG | ((1 << w9) - 1) */
        e_movz32(b, 15u, 1u, 0);
        e_lslv32(b, 15u, 15u, 9u);
        e_sub32_imm(b, 15u, 15u, 1u);
        e_movz32(b, 10u, 0x8000u, 1u);
        e_orr32_reg(b, 15u, 15u, 10u);
        uint32_t brFillDone = e_b_raw(b, 0);

        uint32_t fullFill = b->len;
        patch_b19_local(b, brFull0, fullFill);
        patch_b19_local(b, brFull1, fullFill);
        patch_b19_local(b, brFull2, fullFill);
        patch_b19_local(b, brFull3, fullFill);
        patch_b19_local(b, brFull4, fullFill);
        patch_b19_local(b, brFull5, fullFill);
        /* 2x unrolled stp UNDEF fill for Tier-1 callees */
        e_mov32(b, 9u, 6u);
        e_add32_imm(b, 10u, 9u, 1u);
        e_cmp32(b, 10u, 4u);
        uint32_t brPairSkip = e_bcond_raw(b, A64_HS, 0);
        e_add64_uxtw(b, 10u, 13u, 9u, 3);
        e_sub32_imm(b, 15u, 4u, 1u);
        uint32_t pairLoop = b->len;
        e_stp_off(b, R_UNDEF, R_UNDEF, 10u, 0);
        e_add64_imm(b, 10u, 10u, 16u);
        e_add32_imm(b, 9u, 9u, 2u);
        e_cmp32(b, 9u, 15u);
        e_bcond_raw(b, A64_LO, (int32_t)pairLoop - (int32_t)b->len);
        patch_b19_local(b, brPairSkip, b->len);
        e_cmp32(b, 9u, 4u);
        uint32_t brFlSkip = e_bcond_raw(b, A64_HS, 0);
        e_str64_idx(b, R_UNDEF, 13u, 9u);
        patch_b19_local(b, brFlSkip, b->len);
        e_movz32(b, 15u, 0u, 0);
        patch_b26_local(b, brFillDone, b->len);

        /* Populate nxt ChCallFrame (64B): argPtr = x7 (!= x13 newRegs!) */
        e_ldr64(b, 1u, 5u, 8u); /* thisVal */
        e_stp_off(b, R_ZR, R_ZR, 12u, 0);
        e_stp_off(b, 13u, 7u, 12u, 16);
        e_orr64_lsl32(b, 9u, 3u, 2u); /* fnId | (closure << 32) */
        e_stp_off(b, 9u, 1u, 12u, 32);
        e_orr64_lsl32(b, 9u, 6u, 15u); /* argc | (pad << 32) */
        e_stp_off(b, R_UNDEF, 9u, 12u, 48);

        e_str64(b, 12u, R_VM, (uint32_t)offsetof(ChVmState, fp));
        e_add32_imm(b, 14u, 14u, 1u);
        e_str32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

        e_add64_imm(b, 16u, 16u, CH_JIT_FAST_ENTRY_BYTES);
        e_mov64(b, 0u, 12u);
        e_mov64(b, 1u, 13u);
        e_blr(b, 16u);

        e_ldr32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_sub32_imm(b, 14u, 14u, 1u);
        e_str32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

        e_ldp_post(b, 5u, 30u, R_SP, 16);
        e_str64(b, 1u, R_SP, cg->scratch0Off);
        e_ret(b);
    }

    /* 6. Shared fast inline-alloc + JIT-to-JIT T2_CONSTRUCT subroutine
     *    (x5 = &[ctor, instRootSlot, arg0..], w6 = argc).
     *    Returns w0 = status, stores result object at [sp, #cg->scratch0Off]. */
    if (cg->usedCtorSub) {
        const uint32_t callerNumRegs = cg->vm->funcs[cg->f->rootFnId].numRegs;
        const uint32_t callerBytes = callerNumRegs * 8u;
        const uint32_t ctorObjSize = (uint32_t)(sizeof(ChObjectCell) + CH_CTOR_INLINE_DEFAULT * 4u);

        uint32_t coldCtor = cb->len;
        e_mov64(cb, 0u, R_VM);
        e_mov64(cb, 1u, R_FP);
        e_imm32(cb, 2u, callerNumRegs);
        e_ldr64(cb, 3u, 5u, 0u);  /* ctor */
        e_add64_imm(cb, 4u, 5u, 16u); /* argsPtr */
        e_mov32(cb, 5u, 6u);      /* argc */
        e_add64_imm(cb, 6u, R_SP, 16u + cg->scratch0Off);
        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, construct));
        e_blr(cb, 16u);
        e_ldp_post(cb, 5u, 30u, R_SP, 16);
        e_ret(cb);

        cg->ctorSubMainIdx = b->len;
        e_stp_pre(b, 5u, 30u, R_SP, -16);
        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
        cg_fix(cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldCtor);
        e_ldr64(b, 0u, 5u, 0u); /* ctor */
        e_lsr64(b, 9u, 0u, 48u);
        e_cmp32_val(b, 9u, 0xFFFDu, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCtor);
        e_mov32(b, 2u, 0u); /* clOff */
        cg_fix(cg, 0u, e_cbz32_raw(b, 2u, 0), 1u, 1u, coldCtor);
        e_add64_uxtw(b, 10u, R_CAGE, 2u, 0);
        e_ldr8(b, 9u, 10u, (uint32_t)offsetof(ChCellHeader, flags));
        e_tst32_0x80(b, 9u); /* CH_FLAG_NON_CTOR */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCtor);
        e_ldr32(b, 7u, 10u, (uint32_t)offsetof(ChClosureCell, env)); /* w7 = protoOff */
        cg_fix(cg, 0u, e_cbz32_raw(b, 7u, 0), 1u, 1u, coldCtor);
        e_ldr32(b, 3u, 10u, (uint32_t)offsetof(ChCellHeader, extra)); /* fnId */
        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
        e_cmp32(b, 3u, 9u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCtor);
        /* cfm = vm->funcs + fnId * 96 */
        e_ldr64(b, 11u, R_VM, (uint32_t)offsetof(ChVmState, funcs));
        e_add64_lsl1(b, 12u, 3u, 3u);
        jb_emit(b, 0x8B000000u | (5u << 10) | (12u << 16) | (11u << 5) | 11u);
        e_ldr16(b, 9u, 11u, (uint32_t)offsetof(ChFuncMeta, pad1));
        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, padFast));
        e_cmp32(b, 9u, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCtor);
        e_ldr8(b, 9u, 11u, (uint32_t)offsetof(ChFuncMeta, pad0));
        e_tst32_0x02(b, 9u); /* CH_FUNC_FLAG_DERIVED_CTOR */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCtor);
        e_tst32_0x80(b, 9u); /* CH_FUNC_FLAG_JIT */
        cg_fix(cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldCtor);
        e_ldr64(b, 16u, 11u, (uint32_t)offsetof(ChFuncMeta, aotFn));
        cg_fix(cg, 0u, e_cbz64_raw(b, 16u, 0), 1u, 1u, coldCtor);
        e_ldr16(b, 9u, 11u, (uint32_t)offsetof(ChFuncMeta, ctorInlineCap));
        e_cmp32_imm(b, 9u, CH_CTOR_INLINE_DEFAULT);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldCtor);
        e_ldr32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_cmp32_imm(b, 14u, CH_AOT_MAX_DEPTH);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCtor);
        e_add64_imm(b, 12u, R_FP, (uint32_t)sizeof(ChCallFrame));
        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
        e_cmp64(b, 12u, 9u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCtor);
        e_ldr16(b, 4u, 11u, (uint32_t)offsetof(ChFuncMeta, numRegs));
        if (callerBytes <= 0xFFFu) e_add64_imm(b, 13u, R_REGS, callerBytes);
        else { e_imm32(b, 13u, callerBytes); e_add64_reg(b, 13u, R_REGS, 13u); }
        e_add64_uxtw(b, 9u, 13u, 4u, 3);
        e_ldr64(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
        e_cmp64(b, 9u, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldCtor);
        e_cmp32(b, 4u, 6u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_LO, 0), 1u, 1u, coldCtor);
        /* Check nursery space (48B) BEFORE mutating nurseryPtr */
        e_ldr32(b, 8u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr)); /* w8 = objOff */
        e_add32_imm(b, 9u, 8u, ctorObjSize);
        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
        e_cmp32(b, 9u, 10u);
        cg_fix(cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldCtor);

        /* Commit nursery allocation & init ChObjectCell(cap=8, proto=w7) */
        e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
        e_add64_uxtw(b, 10u, R_CAGE, 8u, 0);
        uint64_t objHdr = (uint64_t)CH_CELL_OBJECT | ((uint64_t)CH_CTOR_INLINE_DEFAULT << 16);
        e_imm64(b, 9u, objHdr);
        e_str64(b, 9u, 10u, 0u);
        e_ldr8(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
        e_str8(b, 9u, 10u, 1u);
        e_str32(b, R_ZR, 10u, (uint32_t)offsetof(ChObjectCell, overflow));
        e_str32(b, 7u, 10u, (uint32_t)offsetof(ChObjectCell, proto));
        uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
        e_imm64(b, 9u, undef2);
        for (uint32_t s = 0; s < CH_CTOR_INLINE_DEFAULT; s += 2u) {
            e_str64(b, 9u, 10u, (uint32_t)sizeof(ChObjectCell) + s * 4u);
        }
        e_mov32(b, 1u, 8u);
        e_movk64(b, 1u, 0xFFFEu, 3); /* x1 = inst */
        e_str64(b, 1u, 5u, 8u);      /* root inst in rootSlots[baseSlot + 1]! */

        /* x7 = &rootSlots[baseSlot + 2] (!= x13 newRegs -> unlocks Tier-1 virtArgsActive!) */
        e_add64_imm(b, 7u, 5u, 16u);
        uint32_t brNoArgs = e_cbz32_raw(b, 6u, 0);
        e_movz32(b, 9u, 0u, 0);
        uint32_t argLoop = b->len;
        e_ldr64_idx(b, 10u, 7u, 9u);
        e_str64_idx(b, 10u, 13u, 9u);
        e_add32_imm(b, 9u, 9u, 1u);
        e_cmp32(b, 9u, 6u);
        e_bcond_raw(b, A64_LO, (int32_t)argLoop - (int32_t)b->len);
        patch_b19_local(b, brNoArgs, b->len);

        /* Tier-2-to-Tier-2 zero-undefined-fill fast path */
        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, jitState));
        uint32_t brFull0 = e_cbz64_raw(b, 9u, 0);
        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChJitState, hotnessCap));
        e_cmp32(b, 3u, 10u);
        uint32_t brFull1 = e_bcond_raw(b, A64_HS, 0);
        e_ldr64(b, 9u, 9u, (uint32_t)offsetof(ChJitState, t2State));
        uint32_t brFull2 = e_cbz64_raw(b, 9u, 0);
        e_ldr8_idx(b, 10u, 9u, 3u);
        e_cmp32_imm(b, 10u, CH_T2_STATE_ACTIVE);
        uint32_t brFull3 = e_bcond_raw(b, A64_NE, 0);
        e_ldr16(b, 10u, 11u, (uint32_t)offsetof(ChFuncMeta, numParams));
        e_cmp32_imm(b, 10u, 30u);
        uint32_t brFull4 = e_bcond_raw(b, A64_HI, 0);
        e_cmp32_imm(b, 6u, 30u);
        uint32_t brFull5 = e_bcond_raw(b, A64_HI, 0);
        e_mov32(b, 9u, 6u);
        e_cmp32(b, 9u, 10u);
        uint32_t brPFSkip = e_bcond_raw(b, A64_HS, 0);
        uint32_t pLoop = b->len;
        e_str64_idx(b, R_UNDEF, 13u, 9u);
        e_add32_imm(b, 9u, 9u, 1u);
        e_cmp32(b, 9u, 10u);
        e_bcond_raw(b, A64_LO, (int32_t)pLoop - (int32_t)b->len);
        patch_b19_local(b, brPFSkip, b->len);
        e_movz32(b, 15u, 1u, 0);
        e_lslv32(b, 15u, 15u, 9u);
        e_sub32_imm(b, 15u, 15u, 1u);
        e_movz32(b, 10u, 0x8000u, 1u);
        e_orr32_reg(b, 15u, 15u, 10u);
        uint32_t brFillDone = e_b_raw(b, 0);

        uint32_t fullFill = b->len;
        patch_b19_local(b, brFull0, fullFill);
        patch_b19_local(b, brFull1, fullFill);
        patch_b19_local(b, brFull2, fullFill);
        patch_b19_local(b, brFull3, fullFill);
        patch_b19_local(b, brFull4, fullFill);
        patch_b19_local(b, brFull5, fullFill);
        e_mov32(b, 9u, 6u);
        e_add32_imm(b, 10u, 9u, 1u);
        e_cmp32(b, 10u, 4u);
        uint32_t brPairSkip = e_bcond_raw(b, A64_HS, 0);
        e_add64_uxtw(b, 10u, 13u, 9u, 3);
        e_sub32_imm(b, 15u, 4u, 1u);
        uint32_t pairLoop = b->len;
        e_stp_off(b, R_UNDEF, R_UNDEF, 10u, 0);
        e_add64_imm(b, 10u, 10u, 16u);
        e_add32_imm(b, 9u, 9u, 2u);
        e_cmp32(b, 9u, 15u);
        e_bcond_raw(b, A64_LO, (int32_t)pairLoop - (int32_t)b->len);
        patch_b19_local(b, brPairSkip, b->len);
        e_cmp32(b, 9u, 4u);
        uint32_t brFlSkip = e_bcond_raw(b, A64_HS, 0);
        e_str64_idx(b, R_UNDEF, 13u, 9u);
        patch_b19_local(b, brFlSkip, b->len);
        e_movz32(b, 15u, 0u, 0);
        patch_b26_local(b, brFillDone, b->len);

        /* Populate nxt ChCallFrame (thisVal = inst in x1, newTarget = ctor in x0, argPtr = x7!) */
        e_stp_off(b, R_ZR, R_ZR, 12u, 0);
        e_stp_off(b, 13u, 7u, 12u, 16);
        e_orr64_lsl32(b, 9u, 3u, 2u);
        e_stp_off(b, 9u, 1u, 12u, 32);
        e_orr64_lsl32(b, 9u, 6u, 15u);
        e_stp_off(b, 0u, 9u, 12u, 48); /* newTarget = ctor, argc | (pad << 32) */

        e_str64(b, 12u, R_VM, (uint32_t)offsetof(ChVmState, fp));
        e_add32_imm(b, 14u, 14u, 1u);
        e_str32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));

        e_add64_imm(b, 16u, 16u, CH_JIT_FAST_ENTRY_BYTES);
        e_mov64(b, 0u, 12u);
        e_mov64(b, 1u, 13u);
        e_blr(b, 16u);

        e_ldr32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_sub32_imm(b, 14u, 14u, 1u);
        e_str32(b, 14u, R_VM, (uint32_t)offsetof(ChVmState, aotDepth));
        e_str64(b, R_FP, R_VM, (uint32_t)offsetof(ChVmState, fp));

        e_ldp_post(b, 5u, 30u, R_SP, 16);
        /* Constructor return rule: if status == OK and retVal is not object/closure, return rooted inst! */
        uint32_t brErrRet = e_cbnz32_raw(b, 0u, 0);
        e_lsr64(b, 9u, 1u, 48u);
        e_cmp32_val(b, 9u, 0xFFFEu, 10u);
        uint32_t brKeep0 = e_bcond_raw(b, A64_EQ, 0);
        e_cmp32_val(b, 9u, 0xFFFDu, 10u);
        uint32_t brKeep1 = e_bcond_raw(b, A64_EQ, 0);
        e_ldr64(b, 1u, 5u, 8u); /* reload possibly GC-relocated inst */
        uint32_t doneRet = b->len;
        patch_b19_local(b, brErrRet, doneRet);
        patch_b19_local(b, brKeep0, doneRet);
        patch_b19_local(b, brKeep1, doneRet);
        e_str64(b, 1u, R_SP, cg->scratch0Off);
        e_ret(b);
    }
}

/* Parallel PHI move emission at end of `predBlk` targeting `succBlk` (single-succ edge!). */
typedef struct {
    uint8_t  dstKind; /* T2_LOC_GP / FP / SPILL */
    uint8_t  dstReg;
    uint16_t dstSpill;
    uint8_t  srcKind; /* T2_LOC_GP / FP / SPILL / 0xFF=const */
    uint8_t  srcReg;
    uint16_t srcSpill;
    uint16_t srcNode;
    uint8_t  isFp;
    uint8_t  done;
} T2PhiMove;

static int t2_loc_eq(uint8_t k1, uint8_t r1, uint16_t s1, uint8_t k2, uint8_t r2, uint16_t s2) {
    if (k1 != k2) return 0;
    if (k1 == T2_LOC_SPILL) return s1 == s2;
    return r1 == r2;
}

static void cg_emit_one_move(const T2Cg *cg, JitBuf *b, const T2PhiMove *m) {
    if (m->srcKind == 0xFFu) {
        if (m->isFp) {
            uint32_t d = (m->dstKind == T2_LOC_FP) ? m->dstReg : 0u;
            uint32_t sd = cg_read_fp(cg, b, m->srcNode, d);
            if (m->dstKind == T2_LOC_FP) { if (sd != m->dstReg) e_fmov_d_d(b, m->dstReg, sd); }
            else e_strd(b, sd, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        } else {
            uint32_t g = (m->dstKind == T2_LOC_GP) ? m->dstReg : 9u;
            uint32_t sg = cg_read_gp(cg, b, m->srcNode, g);
            if (m->dstKind == T2_LOC_GP) { if (sg != m->dstReg) e_mov64(b, m->dstReg, sg); }
            else e_str64(b, sg, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        }
        return;
    }
    if (m->isFp) {
        if (m->dstKind == T2_LOC_FP && m->srcKind == T2_LOC_FP) {
            e_fmov_d_d(b, m->dstReg, m->srcReg);
        } else if (m->dstKind == T2_LOC_FP && m->srcKind == T2_LOC_SPILL) {
            e_ldrd(b, m->dstReg, R_SP, cg->spillBaseOff + (uint32_t)m->srcSpill * 8u);
        } else if (m->dstKind == T2_LOC_SPILL && m->srcKind == T2_LOC_FP) {
            e_strd(b, m->srcReg, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        } else {
            e_ldrd(b, 0u, R_SP, cg->spillBaseOff + (uint32_t)m->srcSpill * 8u);
            e_strd(b, 0u, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        }
    } else {
        if (m->dstKind == T2_LOC_GP && m->srcKind == T2_LOC_GP) {
            e_mov64(b, m->dstReg, m->srcReg);
        } else if (m->dstKind == T2_LOC_GP && m->srcKind == T2_LOC_SPILL) {
            e_ldr64(b, m->dstReg, R_SP, cg->spillBaseOff + (uint32_t)m->srcSpill * 8u);
        } else if (m->dstKind == T2_LOC_SPILL && m->srcKind == T2_LOC_GP) {
            e_str64(b, m->srcReg, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        } else {
            e_ldr64(b, 9u, R_SP, cg->spillBaseOff + (uint32_t)m->srcSpill * 8u);
            e_str64(b, 9u, R_SP, cg->spillBaseOff + (uint32_t)m->dstSpill * 8u);
        }
    }
}

static void cg_emit_phi_moves(T2Cg *cg, JitBuf *b, uint16_t predBlk, uint16_t succBlk) {
    const T2Func *f = cg->f;
    T2PhiMove moves[64];
    uint32_t nMoves = 0;

    for (uint16_t nid = f->blocks[succBlk].head; nid != T2_NONE; nid = f->nodes[nid].nextInBlock) {
        const T2Node *pn = &f->nodes[nid];
        if ((pn->flags & T2F_DEAD) != 0u) continue;
        if (pn->op != T2_PHI) break;
        const T2RegAssign *da = &f->assign[nid];
        if (da->kind == T2_LOC_NONE || da->kind == T2_LOC_VOBJ) continue;
        uint16_t srcId = T2_NONE;
        for (uint16_t k = 0; k < pn->extraLen; k += 2u) {
            if (f->extraPool[pn->extraOff + k] == predBlk) {
                srcId = (uint16_t)f->extraPool[pn->extraOff + k + 1u];
                break;
            }
        }
        if (srcId == T2_NONE || srcId == nid) continue;
        const T2RegAssign *sa = &f->assign[srcId];
        uint8_t sk = (sa->kind == T2_LOC_NONE) ? 0xFFu : sa->kind;
        if (sk != 0xFFu && t2_loc_eq(da->kind, da->physReg, da->spillSlot, sk, sa->physReg, sa->spillSlot)) {
            continue;
        }
        if (nMoves >= 64u) { cg->fail = 1; return; }
        moves[nMoves++] = (T2PhiMove){
            da->kind, da->physReg, da->spillSlot,
            sk, sa->physReg, sa->spillSlot, srcId,
            (uint8_t)(pn->type == T2_TY_F64), 0u
        };
    }
    if (nMoves == 0u) return;

    /* Emit acyclic moves first, then break any remaining cycles using x16 (GP) / d2 (FP) */
    uint32_t remaining = nMoves;
    while (remaining > 0u) {
        int progressed = 0;
        for (uint32_t i = 0; i < nMoves; i++) {
            if (moves[i].done) continue;
            int dstBusy = 0;
            for (uint32_t j = 0; j < nMoves; j++) {
                if (moves[j].done || i == j || moves[j].srcKind == 0xFFu) continue;
                if (t2_loc_eq(moves[i].dstKind, moves[i].dstReg, moves[i].dstSpill,
                              moves[j].srcKind, moves[j].srcReg, moves[j].srcSpill)) {
                    dstBusy = 1; break;
                }
            }
            if (!dstBusy) {
                cg_emit_one_move(cg, b, &moves[i]);
                moves[i].done = 1u;
                remaining--;
                progressed = 1;
            }
        }
        if (!progressed) {
            /* Break cycle: save one pending move's src into scratch x16 / d2 and redirect its src */
            for (uint32_t i = 0; i < nMoves; i++) {
                if (moves[i].done || moves[i].srcKind == 0xFFu) continue;
                if (moves[i].isFp) {
                    if (moves[i].srcKind == T2_LOC_FP) e_fmov_d_d(b, 2u, moves[i].srcReg);
                    else e_ldrd(b, 2u, R_SP, cg->spillBaseOff + (uint32_t)moves[i].srcSpill * 8u);
                    moves[i].srcKind = T2_LOC_FP;
                    moves[i].srcReg = 2u;
                } else {
                    if (moves[i].srcKind == T2_LOC_GP) e_mov64(b, 16u, moves[i].srcReg);
                    else e_ldr64(b, 16u, R_SP, cg->spillBaseOff + (uint32_t)moves[i].srcSpill * 8u);
                    moves[i].srcKind = T2_LOC_GP;
                    moves[i].srcReg = 16u;
                }
                break;
            }
        }
    }
}

static uint32_t t2_fcmp_cond(uint32_t op) {
    switch (op) {
        case CH_OP_LT:         return A64_MI;
        case CH_OP_LE:         return A64_LS;
        case CH_OP_GT:         return A64_GT;
        case CH_OP_GE:         return A64_GE;
        case CH_OP_EQ:
        case CH_OP_STRICT_EQ:  return A64_EQ;
        case CH_OP_NEQ:
        case CH_OP_STRICT_NEQ: return A64_NE;
        default:               return A64_EQ;
    }
}

static uint32_t t2_icmp_cond(uint32_t op) {
    switch (op) {
        case CH_OP_LT:         return A64_LT;
        case CH_OP_LE:         return A64_LE;
        case CH_OP_GT:         return A64_GT;
        case CH_OP_GE:         return A64_GE;
        case CH_OP_EQ:
        case CH_OP_STRICT_EQ:  return A64_EQ;
        case CH_OP_NEQ:
        case CH_OP_STRICT_NEQ: return A64_NE;
        default:               return A64_EQ;
    }
}

static void cg_emit_epilogue(const T2Cg *cg, JitBuf *b) {
    /* Restore used callee-saved FP regs (d8..d15) */
    uint32_t fOff = cg->calleeFpOff;
    for (uint32_t r = 8u; r < 16u; r += 2u) {
        if ((cg->f->usedCalleeFpMask & (3u << r)) != 0u) {
            e_ldpd_off(b, r, r + 1u, R_SP, (int32_t)fOff);
            fOff += 16u;
        }
    }
    /* Restore used callee-saved GP regs (x21, x24, x25) */
    uint32_t gOff = cg->calleeGpOff;
    if ((cg->f->usedCalleeGpMask & ((1u << 21) | (1u << 24))) != 0u) {
        e_ldp_off(b, 21u, 24u, R_SP, (int32_t)gOff);
        gOff += 16u;
    }
    if ((cg->f->usedCalleeGpMask & (1u << 25)) != 0u) {
        e_ldr64(b, 25u, R_SP, gOff);
    }
    e_ldp_off(b, 20u, 22u, R_SP, 16);
    if (cg->frameBytes <= 504u) {
        e_ldp_post(b, 29u, 30u, R_SP, (int32_t)cg->frameBytes);
    } else {
        e_ldp_off(b, 29u, 30u, R_SP, 0);
        e_add64_imm(b, R_SP, R_SP, cg->frameBytes);
    }
    e_ret(b);
}

/* Pack SmallValue into w10 from JSValue/F64/I32/OBJ32/BOOL.
 * Uses compact shared per-function subroutines for F64 and ANY (3 insns inline vs 80!).
 * Clobbers x1, x9, x10, x16, x30, d0. Preserves w0 and ALL allocated GP & FP regs! */
static void cg_pack_sv_w10(
    T2Cg *cg, JitBuf *b, uint8_t valTy, uint16_t valNode,
    uint32_t coldBoxIdx, uint8_t stream
) {
    if (valTy == T2_TY_OBJ32) {
        uint32_t vr = cg_read_gp(cg, b, valNode, 10u);
        e_mov32(b, 10u, vr); /* CH_STAG_OBJECT == 0 */
        return;
    }
    if (valTy == T2_TY_BOOL) {
        uint32_t vr = cg_read_gp(cg, b, valNode, 10u);
        e_and32_mask_bits(b, 10u, vr, 1u);
        e_movz32(b, 9u, CH_SV_FALSE, 0);
        e_add32_imm(b, 16u, 9u, 8u); /* CH_SV_TRUE = 39 */
        e_cmp32_imm(b, 10u, 0u);
        e_csel32(b, 10u, 16u, 9u, A64_NE);
        return;
    }
    if (valTy == T2_TY_I32) {
        uint32_t vr = cg_read_gp(cg, b, valNode, 10u);
        e_lsl32(b, 10u, vr, 3u);
        e_asr32(b, 16u, 10u, 3u);
        e_cmp32(b, vr, 16u);
        uint32_t brOut = e_bcond_raw(b, A64_NE, 0);
        e_orr32_3(b, 10u, 10u);
        uint32_t brOk = e_b_raw(b, 0);
        patch_b19_local(b, brOut, b->len);
        e_scvtf_d_w(b, 0u, vr);
        e_fmov_x_d(b, 1u, 0u);
        cg_fix(cg, stream, e_b_raw(b, 0), 0u, 1u, coldBoxIdx);
        patch_b26_local(b, brOk, b->len);
        return;
    }
    if (valTy == T2_TY_F64) {
        uint32_t vd = cg_read_fp(cg, b, valNode, 0u);
        if (vd != 0u) e_fmov_d_d(b, 0u, vd);
        cg->usedPackF64Sub = 1u;
        cg_fix(cg, stream, e_bl_raw(b, 0), 0u, 8u, 0u);
        cg_fix(cg, stream, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldBoxIdx);
        return;
    }
    /* T2_TY_ANY */
    cg_load_as_any(cg, b, valNode, 1u);
    cg->usedPackAnySub = 1u;
    cg_fix(cg, stream, e_bl_raw(b, 0), 0u, 7u, 0u);
    cg_fix(cg, stream, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldBoxIdx);
}

/* Compact 4-instruction generational write barrier (x16 = objPtr, w0 = objOff, w10 = sv).
 * Nursery containers skip in 3 instructions; old-gen containers BL to shared wbSubColdIdx! */
static void cg_emit_wb(T2Cg *cg, JitBuf *b, uint32_t objPtrReg, uint32_t objOffReg, uint32_t svReg) {
    (void)objOffReg; (void)svReg;
    e_ldr8(b, 9u, objPtrReg, (uint32_t)offsetof(ChCellHeader, flags));
    e_tst32_0x08(b, 9u); /* CH_FLAG_OLD_GEN */
    uint32_t brNurs = e_bcond_raw(b, A64_EQ, 0);
    cg->usedWbSub = 1u;
    cg_fix(cg, 0u, e_bl_raw(b, 0), 0u, 6u, 0u);
    patch_b19_local(b, brNurs, b->len);
}

/* Pack T2DeoptLoc for SSA node `nid` relative to a deopt point's virtual object list */
static T2DeoptLoc t2_pack_loc(const T2Func *f, uint16_t nid, const uint16_t *vobjIds, uint16_t numVObjs) {
    T2DeoptLoc loc;
    memset(&loc, 0, sizeof(loc));
    if (nid == T2_NONE) {
        loc.kind = T2_DLOC_CONST_ANY;
        loc.constVal = CH_ETAG_UNDEFINED;
        return loc;
    }
    const T2Node *n = &f->nodes[nid];
    if (n->type == T2_TY_VOBJ) {
        for (uint16_t v = 0; v < numVObjs; v++) {
            if (vobjIds[v] == nid) {
                loc.kind = T2_DLOC_VOBJ_REF;
                loc.spillOrVObj = v;
                return loc;
            }
        }
        loc.kind = T2_DLOC_CONST_ANY;
        loc.constVal = CH_ETAG_UNDEFINED;
        return loc;
    }
    const T2RegAssign *ra = &f->assign[nid];
    if (n->op == T2_CONST_ANY && (t2_const_any_is_prim(n->imm64) || ra->kind == T2_LOC_NONE)) {
        loc.kind = T2_DLOC_CONST_ANY; loc.constVal = n->imm64; return loc;
    }
    if (n->op == T2_CONST_F64) { loc.kind = T2_DLOC_CONST_ANY; loc.constVal = n->imm64; return loc; }
    if (n->op == T2_CONST_I32) {
        loc.kind = T2_DLOC_CONST_ANY;
        loc.constVal = ch_f64_to_u64_nonan((double)(int32_t)n->imm0);
        return loc;
    }
    if (n->op == T2_CONST_BOOL) {
        loc.kind = T2_DLOC_CONST_ANY;
        loc.constVal = n->imm0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        return loc;
    }
    if (ra->kind == T2_LOC_GP) {
        loc.regOrIdx = ra->physReg;
        loc.kind = (n->type == T2_TY_I32) ? T2_DLOC_GP_I32
                 : (n->type == T2_TY_BOOL) ? T2_DLOC_GP_BOOL
                 : (n->type == T2_TY_OBJ32) ? T2_DLOC_GP_OBJ32 : T2_DLOC_GP_ANY;
        return loc;
    }
    if (ra->kind == T2_LOC_FP) {
        loc.kind = T2_DLOC_FP_F64;
        loc.regOrIdx = ra->physReg;
        return loc;
    }
    if (ra->kind == T2_LOC_SPILL) {
        loc.spillOrVObj = ra->spillSlot;
        loc.kind = (n->type == T2_TY_F64) ? T2_DLOC_SPILL_F64
                 : (n->type == T2_TY_I32) ? T2_DLOC_SPILL_I32
                 : (n->type == T2_TY_BOOL) ? T2_DLOC_SPILL_BOOL
                 : (n->type == T2_TY_OBJ32) ? T2_DLOC_SPILL_OBJ32 : T2_DLOC_SPILL_ANY;
        return loc;
    }
    loc.kind = T2_DLOC_CONST_ANY;
    loc.constVal = CH_ETAG_UNDEFINED;
    return loc;
}

static T2DeoptMeta *t2_build_deopt_meta(ChJitState *jst, const T2Cg *cg) {
    const T2Func *f = cg->f;
    uint32_t totFrames = 0, totRegs = 0, totVObjs = 0, totVSlots = 0;
    for (uint32_t di = 0; di < cg->numDeoptSites; di++) {
        uint16_t innerFs = cg->deoptFsIds[di];
        const T2FrameState *tfs = &f->frameStates[innerFs];
        totVObjs += tfs->numVObjs;
        for (uint16_t v = 0; v < tfs->numVObjs; v++) {
            totVSlots += f->fsVObjs[tfs->vobjOff + v].numSlots;
        }
        for (uint16_t fsi = innerFs; fsi != T2_NONE; fsi = f->frameStates[fsi].parentState) {
            totFrames++;
            totRegs += f->frameStates[fsi].numLiveRegs;
        }
    }

    size_t szMeta = sizeof(T2DeoptMeta);
    size_t szPts = (size_t)(cg->numDeoptSites ? cg->numDeoptSites : 1u) * sizeof(T2DeoptPointDesc);
    size_t szFrms = (size_t)(totFrames ? totFrames : 1u) * sizeof(T2DeoptFrameDesc);
    size_t szRegs = (size_t)(totRegs ? totRegs : 1u) * sizeof(T2DeoptRegEntry);
    size_t szVObjs = (size_t)(totVObjs ? totVObjs : 1u) * sizeof(T2DeoptVObjDesc);
    size_t szVSlots = (size_t)(totVSlots ? totVSlots : 1u) * sizeof(T2DeoptLoc);

    uint8_t *blob = (uint8_t *)ch_jit_alloc_data(jst, szMeta + szPts + szFrms + szRegs + szVObjs + szVSlots + 64u);
    if (!blob) return NULL;
    size_t off = 0;
    T2DeoptMeta *meta = (T2DeoptMeta *)(blob + off); off = (off + szMeta + 7u) & ~(size_t)7u;
    meta->points = (T2DeoptPointDesc *)(blob + off); off = (off + szPts + 7u) & ~(size_t)7u;
    meta->frames = (T2DeoptFrameDesc *)(blob + off); off = (off + szFrms + 7u) & ~(size_t)7u;
    meta->regEntries = (T2DeoptRegEntry *)(blob + off); off = (off + szRegs + 7u) & ~(size_t)7u;
    meta->vobjs = (T2DeoptVObjDesc *)(blob + off); off = (off + szVObjs + 7u) & ~(size_t)7u;
    meta->vobjSlots = (T2DeoptLoc *)(blob + off);

    meta->rootFnId = f->rootFnId;
    meta->spillBaseOff = cg->spillBaseOff;
    meta->numPoints = cg->numDeoptSites;
    meta->numFrames = totFrames;
    meta->numRegEntries = totRegs;
    meta->numVObjs = totVObjs;
    meta->numVObjSlots = totVSlots;
    meta->bakedEpoch = f->bakedEpoch;
    meta->t2CodePtr = NULL;

    uint32_t fCur = 0, rCur = 0, vCur = 0, vsCur = 0;
    for (uint32_t di = 0; di < cg->numDeoptSites; di++) {
        uint16_t innerFs = cg->deoptFsIds[di];
        const T2FrameState *tfs = &f->frameStates[innerFs];
        T2DeoptPointDesc *pt = &meta->points[di];
        pt->vobjsOff = vCur;
        pt->numVObjs = tfs->numVObjs;

        uint16_t vobjIds[64];
        for (uint16_t v = 0; v < tfs->numVObjs && v < 64u; v++) {
            vobjIds[v] = f->fsVObjs[tfs->vobjOff + v].vobjNodeId;
        }
        for (uint16_t v = 0; v < tfs->numVObjs; v++) {
            const T2FsVObj *svo = &f->fsVObjs[tfs->vobjOff + v];
            T2DeoptVObjDesc *dvo = &meta->vobjs[vCur++];
            dvo->constProtoOff = svo->constProtoOff;
            dvo->shapeId = svo->shapeId;
            dvo->inlineCap = svo->inlineCap;
            dvo->numSlots = svo->numSlots;
            dvo->slotsOff = vsCur;
            dvo->protoLoc = t2_pack_loc(f, svo->protoNodeId, vobjIds, tfs->numVObjs);
            for (uint16_t s = 0; s < svo->numSlots; s++) {
                meta->vobjSlots[vsCur++] = t2_pack_loc(f, svo->slotNodes[s], vobjIds, tfs->numVObjs);
            }
        }

        /* Collect frame chain outermost (root, idx 0) .. innermost */
        uint16_t chain[T2_MAX_INLINE_DEPTH + 2u];
        uint16_t depth = 0;
        for (uint16_t fsi = innerFs; fsi != T2_NONE && depth < T2_MAX_INLINE_DEPTH + 2u; fsi = f->frameStates[fsi].parentState) {
            chain[depth++] = fsi;
        }
        pt->framesOff = fCur;
        pt->numFrames = depth;
        for (int32_t k = (int32_t)depth - 1; k >= 0; k--) {
            const T2FrameState *sfs = &f->frameStates[chain[k]];
            T2DeoptFrameDesc *dfd = &meta->frames[fCur++];
            dfd->fnId = sfs->fnId;
            dfd->pc = sfs->pc;
            dfd->parentResumePc = sfs->parentResumePc;
            dfd->callSiteDstReg = sfs->callSiteDstReg;
            dfd->argc = sfs->argc;
            dfd->isCtor = sfs->isCtor;
            dfd->numRegs = sfs->numLiveRegs;
            dfd->pad = 0u;
            dfd->regsOff = rCur;
            if (k == (int32_t)depth - 1) {
                dfd->thisLoc = (T2DeoptLoc){ T2_DLOC_ROOT_THIS, 0, 0, 0 };
                dfd->closureLoc = (T2DeoptLoc){ T2_DLOC_ROOT_CL, 0, 0, 0 };
                dfd->newTargetLoc = (T2DeoptLoc){ T2_DLOC_CONST_ANY, 0, 0, CH_ETAG_UNDEFINED };
            } else {
                dfd->thisLoc = t2_pack_loc(f, sfs->thisValNode, vobjIds, tfs->numVObjs);
                dfd->closureLoc = t2_pack_loc(f, sfs->closureNode, vobjIds, tfs->numVObjs);
                dfd->newTargetLoc = sfs->isCtor
                    ? t2_pack_loc(f, sfs->newTargetNode, vobjIds, tfs->numVObjs)
                    : (T2DeoptLoc){ T2_DLOC_CONST_ANY, 0, 0, CH_ETAG_UNDEFINED };
            }
            for (uint8_t r = 0; r < sfs->numLiveRegs; r++) {
                T2FsReg fr = f->fsRegs[sfs->liveOff + r];
                meta->regEntries[rCur].jsReg = fr.jsReg;
                meta->regEntries[rCur].loc = t2_pack_loc(f, fr.nodeId, vobjIds, tfs->numVObjs);
                rCur++;
            }
        }
    }
    return meta;
}

static int t2_codegen_and_commit(
    ChVmState *vm, ChJitState *jst, T2Func *f, const uint16_t *nodePos, const uint64_t *blkLiveOut
) {
    T2Cg cg;
    memset(&cg, 0, sizeof(cg));
    cg.f = f;
    cg.vm = vm;
    cg.nodePos = nodePos;
    cg.blkLiveOut = blkLiveOut;
    jb_init(&cg.mainB, f->numNodes * 10u + 256u);
    jb_init(&cg.coldB, f->numNodes * 6u + 256u);
    if (cg.mainB.oom || cg.coldB.oom) { jb_free(&cg.mainB); jb_free(&cg.coldB); return 0; }

    /* Compute maxCallArgs */
    cg.maxCallArgs = 0u;
    for (uint32_t id = 0; id < f->numNodes; id++) {
        const T2Node *n = &f->nodes[id];
        if ((n->flags & T2F_DEAD) == 0u &&
            (n->op == T2_CALL || n->op == T2_CALL_METHOD || n->op == T2_CONSTRUCT)) {
            if (n->imm0 > cg.maxCallArgs) cg.maxCallArgs = n->imm0;
        }
    }

    /* Stack frame layout (all offsets 8/16-byte aligned from SP):
     *   [0..15]:  saved x29, x30
     *   [16..31]: saved x20 (R_FP), x22 (R_REGS)
     *   [32..47]: scratch0 (8B) + scratch1 (8B)
     *   [calleeGpOff ..]: used subset of x21, x24, x25
     *   [calleeFpOff ..]: used pairs of d8..d15
     *   [spillBaseOff ..]: numSpillSlots * 8B
     *   [rootBlockOff ..]: sizeof(ChRootBlock) == 24B
     *   [rootSlotsOff ..]: (maxSafeRoots + maxCallArgs) * 8B */
    uint32_t off = 48u;
    cg.scratch0Off = 32u;
    cg.calleeGpOff = off;
    if ((f->usedCalleeGpMask & ((1u << 21) | (1u << 24))) != 0u) off += 16u;
    if ((f->usedCalleeGpMask & (1u << 25)) != 0u) off += 16u;
    cg.calleeFpOff = off;
    for (uint32_t r = 8u; r < 16u; r += 2u) {
        if ((f->usedCalleeFpMask & (3u << r)) != 0u) off += 16u;
    }
    cg.spillBaseOff = off;
    off += f->numSpillSlots * 8u;
    off = (off + 7u) & ~7u;
    cg.rootBlockOff = off;
    off += 24u;
    cg.rootSlotsOff = off;
    off += (f->maxSafeRoots + cg.maxCallArgs + 4u) * 8u;
    cg.frameBytes = (off + 15u) & ~15u;
    if (cg.frameBytes > 3840u) {
        jb_free(&cg.mainB); jb_free(&cg.coldB);
        return 0;
    }

    JitBuf *b = &cg.mainB;
    JitBuf *cb = &cg.coldB;

    /* --- Shared t2DeoptTrampoline at start of coldB --- */
    cg.deoptTrampColdIdx = cb->len;
    e_add64_imm(cb, 17u, R_SP, 0u); /* x17 = original SP (points to spill slots & scratch0!) */
    e_sub64_imm(cb, R_SP, R_SP, 512u);
    for (uint32_t r = 0; r < 30u; r += 2u) e_stp_off(cb, r, r + 1u, R_SP, (int32_t)(r * 8u));
    for (uint32_t d = 0; d < 32u; d += 2u) e_stpd_off(cb, d, d + 1u, R_SP, (int32_t)(256u + d * 8u));
    e_mov64(cb, 0u, R_VM);
    e_mov64(cb, 1u, R_FP);
    e_add64_imm(cb, 2u, R_SP, 0u);   /* gpRegs */
    e_add64_imm(cb, 3u, R_SP, 256u); /* fpRegs */
    e_mov64(cb, 4u, 17u);            /* spillBaseBytes (original SP) */
    cg.metaImmColdIdx = cb->len;
    e_movz64(cb, 5u, 0, 0);          /* patched with T2DeoptMeta * */
    e_movk64(cb, 5u, 0, 1);
    e_movk64(cb, 5u, 0, 2);
    e_movk64(cb, 5u, 0, 3);
    e_mov32(cb, 6u, 16u);            /* deoptId */
    e_add64_imm(cb, 7u, 17u, cg.scratch0Off); /* &outRet */
    e_ldr64(cb, 9u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, t2Deopt));
    e_blr(cb, 9u);
    e_add64_imm(cb, R_SP, R_SP, 512u);
    e_ldr64(cb, 1u, R_SP, cg.scratch0Off);
    e_ldr64(cb, R_CAGE, R_VM, (uint32_t)offsetof(ChVmState, cageBase));
    cg_fix(&cg, 1u, e_b_raw(cb, 0), 0u, 3u, 0u); /* B26 -> TGT_RET_EPIL */

    /* --- Entry 0: Public ChAotFn Wrapper (0 .. 31, identical ABI to Tier-1!) --- */
    e_stp_pre(b, 29, 30, R_SP, -112);
    e_add64_imm(b, 29, R_SP, 0);
    e_stp_off(b, 19, 20, R_SP, 16);
    e_stp_off(b, 21, 22, R_SP, 32);
    e_stp_off(b, 23, 24, R_SP, 48);
    e_stp_off(b, 25, 26, R_SP, 64);
    e_stp_off(b, 27, 28, R_SP, 80);

    e_mov64(b, R_VM, 0);
    e_mov64(b, 21, 2); /* outRet */
    e_ldr64(b, R_CAGE, R_VM, (uint32_t)offsetof(ChVmState, cageBase));
    e_movz64(b, R_TAGBASE, 0xFFF9u, 3);
    e_imm64(b, R_HELPERS, (uint64_t)(uintptr_t)&g_jit_helpers);
    e_imm64(b, R_UNDEF, CH_ETAG_UNDEFINED);

    e_mov64(b, 0, 1); /* fp */
    e_ldr64(b, 1, 0, (uint32_t)offsetof(ChCallFrame, regs));
    uint32_t blFast = e_bl_raw(b, 0);
    uint32_t brSkipOut = e_cbnz32_raw(b, 0, 0);
    e_str64(b, 1, 21, 0);
    patch_b19_local(b, brSkipOut, b->len);

    e_ldp_off(b, 27, 28, R_SP, 80);
    e_ldp_off(b, 25, 26, R_SP, 64);
    e_ldp_off(b, 23, 24, R_SP, 48);
    e_ldp_off(b, 21, 22, R_SP, 32);
    e_ldp_off(b, 19, 20, R_SP, 16);
    e_ldp_post(b, 29, 30, R_SP, 112);
    e_ret(b);

    if (b->len > CH_JIT_FAST_ENTRY_WORDS) cg.fail = 1;
    while (b->len < CH_JIT_FAST_ENTRY_WORDS) e_nop(b);
    patch_b26_local(b, blFast, CH_JIT_FAST_ENTRY_WORDS);

    /* --- Entry 1: fastEntry (+128 bytes; x0 = fp, x1 = regs; returns w0 = status, x1 = retVal) --- */
    if (cg.frameBytes <= 504u) {
        e_stp_pre(b, 29, 30, R_SP, -(int32_t)cg.frameBytes);
    } else {
        e_sub64_imm(b, R_SP, R_SP, cg.frameBytes);
        e_stp_off(b, 29, 30, R_SP, 0);
    }
    e_add64_imm(b, 29, R_SP, 0);
    e_stp_off(b, 20, 22, R_SP, 16);
    {
        uint32_t gOff = cg.calleeGpOff;
        if ((f->usedCalleeGpMask & ((1u << 21) | (1u << 24))) != 0u) {
            e_stp_off(b, 21u, 24u, R_SP, (int32_t)gOff);
            gOff += 16u;
        }
        if ((f->usedCalleeGpMask & (1u << 25)) != 0u) {
            e_str64(b, 25u, R_SP, gOff);
        }
        uint32_t fOff = cg.calleeFpOff;
        for (uint32_t r = 8u; r < 16u; r += 2u) {
            if ((f->usedCalleeFpMask & (3u << r)) != 0u) {
                e_stpd_off(b, r, r + 1u, R_SP, (int32_t)fOff);
                fOff += 16u;
            }
        }
    }
    e_mov64(b, R_FP, 0);
    e_mov64(b, R_REGS, 1);

    /* Combined fuel / debugger prologue check */
    uint32_t dbgFuelCold = cb->len;
    e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    jb_emit(b, 0xF240853Fu); /* tst x9, #0x00000003FFFFFFFF */
    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, dbgFuelCold);

    /* If this Tier-2 function has inlined callees, verify frame/reg room ONCE in prologue so
     * multi-frame deoptimization can NEVER overflow vm->frames or vm->regStack! */
    uint32_t interpFallbackCold = cb->len;
    e_ldr32(cb, 10u, R_VM, (uint32_t)offsetof(ChVmState, debugFlags));
    e_tst32_0x03(cb, 10u);
    uint32_t brNotDbg = e_bcond_raw(cb, A64_EQ, 0);
    uint32_t runInterpCold = cb->len;
    /* Clear CH_FRAME_LIVE_MASK_FLAG and fill trailing regs with UNDEF before entering interpreter! */
    e_ldr32(cb, 9u, R_FP, (uint32_t)offsetof(ChCallFrame, pad));
    e_tst32_reg(cb, 9u, 9u); /* check sign bit? safer: lsr 31 */
    e_lsr32(cb, 9u, 9u, 31u);
    uint32_t brNoMask = e_cbz32_raw(cb, 9u, 0);
    e_str32(cb, R_ZR, R_FP, (uint32_t)offsetof(ChCallFrame, pad));
    {
        const ChFuncMeta *rfm = &vm->funcs[f->rootFnId];
        for (uint32_t r = rfm->numParams; r < rfm->numRegs; r++) {
            e_str64(cb, R_UNDEF, R_REGS, r * 8u);
        }
    }
    patch_b19_local(cb, brNoMask, cb->len);
    e_mov64(cb, 0u, R_VM);
    e_mov64(cb, 1u, R_FP);
    e_add64_imm(cb, 2u, R_SP, cg.scratch0Off);
    e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, dispatchInterpreted));
    e_blr(cb, 16u);
    e_ldr64(cb, 1u, R_SP, cg.scratch0Off);
    e_ldr64(cb, R_CAGE, R_VM, (uint32_t)offsetof(ChVmState, cageBase));
    cg_fix(&cg, 1u, e_b_raw(cb, 0), 0u, 3u, 0u);
    patch_b19_local(cb, brNotDbg, cb->len);
    e_ldr32(cb, 10u, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
    uint32_t brNoFuel = e_cbz32_raw(cb, 10u, 0);
    e_mov64(cb, 0u, R_VM);
    e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, fuelTick));
    e_blr(cb, 16u);
    uint32_t brFuelOk = e_cbz32_raw(cb, 0u, 0);
    cg_fix(&cg, 1u, e_b_raw(cb, 0), 0u, 3u, 0u);
    patch_b19_local(cb, brNoFuel, cb->len);
    patch_b19_local(cb, brFuelOk, cb->len);
    uint32_t brFuelBack = e_b_raw(cb, 0);
    (void)interpFallbackCold;

    if (f->maxInlineDepth > 0u) {
        e_add64_imm(b, 9u, R_FP, f->maxInlineDepth * (uint32_t)sizeof(ChCallFrame));
        e_ldr64(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, frameEnd));
        e_cmp64(b, 9u, 10u);
        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, runInterpCold);
        uint32_t regBytes = f->maxTotalInlineRegs * 8u;
        if (regBytes <= 0xFFFu) e_add64_imm(b, 9u, R_REGS, regBytes);
        else { e_imm32(b, 9u, regBytes); e_add64_reg(b, 9u, R_REGS, 9u); }
        e_ldr64(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, regEnd));
        e_cmp64(b, 9u, 10u);
        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, runInterpCold);
    }
    cg_fix(&cg, 1u, brFuelBack, 0u, 2u, b->len);

    /* --- Emit all reachable basic blocks in RPO order --- */
    for (uint32_t ri = 0; ri < f->rpoCount && !cg.fail && !b->oom && !cb->oom; ri++) {
        uint16_t blkId = f->rpoOrder[ri];
        cg.blkOff[blkId] = b->len;
        uint16_t nextRpoBlk = (ri + 1u < f->rpoCount) ? f->rpoOrder[ri + 1u] : T2_NONE;

        for (uint16_t nid = f->blocks[blkId].head; nid != T2_NONE && !cg.fail; nid = f->nodes[nid].nextInBlock) {
            const T2Node *n = &f->nodes[nid];
            if ((n->flags & T2F_DEAD) != 0u || n->type == T2_TY_VOBJ) continue;

            switch (n->op) {
                case T2_NOP:
                case T2_PHI:
                    break;

                case T2_CONST_ANY: {
                    if (f->assign[nid].kind == T2_LOC_NONE) break;
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    if (n->imm64 == CH_ETAG_UNDEFINED) e_mov64(b, d, R_UNDEF);
                    else e_imm64(b, d, n->imm64);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_CONST_F64: {
                    if (f->assign[nid].kind == T2_LOC_NONE) break;
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    if (n->imm64 == 0u) e_fmov_d_x(b, dd, R_ZR);
                    else { e_imm64(b, 9u, n->imm64); e_fmov_d_x(b, dd, 9u); }
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_CONST_I32:
                case T2_CONST_BOOL: {
                    if (f->assign[nid].kind == T2_LOC_NONE) break;
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_imm32(b, d, n->imm0);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_PARAM: {
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_ldr64(b, d, R_REGS, n->imm0 * 8u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_THIS: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    if (n->imm0 == 3u) {
                        e_ldr64(b, d, R_FP, (uint32_t)offsetof(ChCallFrame, newTarget));
                    } else if (n->imm0 == 2u) {
                        e_ldr32(b, d, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                        e_movk64(b, d, 0xFFFDu, 3);
                    } else if (n->imm0 == 1u) {
                        e_ldr64(b, d, R_FP, (uint32_t)offsetof(ChCallFrame, thisVal));
                    } else {
                        /* Sloppy this: fast path object/closure/null/undef, cold boxThis */
                        uint32_t coldSl = cb->len;
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_safepoint_save(&cg, cb, &ss, 0u);
                        e_mov64(cb, 0u, R_VM);
                        e_mov64(cb, 1u, R_FP);
                        e_add64_imm(cb, 2u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, loadThisSloppy));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        uint32_t brBack = e_b_raw(cb, 0);

                        e_ldr64(b, d, R_FP, (uint32_t)offsetof(ChCallFrame, thisVal));
                        e_lsr64(b, 9u, d, 48u);
                        e_cmp32_val(b, 9u, 0xFFFEu, 10u);
                        uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp32_val(b, 9u, 0xFFFDu, 10u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSl);
                        patch_b19_local(b, brObj, b->len);
                        cg_fix(&cg, 1u, brBack, 0u, 2u, b->len);
                    }
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                /* ---- Guards & Conversions ---- */
                case T2_GUARD_EPOCH: {
                    e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, picEpoch));
                    e_cmp32_val(b, 9u, n->imm0, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_OBJ: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFEu, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 10u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 10u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
                    e_ldr8(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9u, CH_CELL_OBJECT);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    if (d != 10u) e_mov32(b, d, 10u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_GUARD_SHAPE: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 9u, n->imm0, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_SHAPE_SET: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    uint32_t shapes[4] = { n->imm0, n->imm1, (uint32_t)n->imm64, (uint32_t)(n->imm64 >> 32) };
                    uint32_t okBrs[4], nOk = 0;
                    uint32_t lastIdx = 0;
                    for (uint32_t k = 0; k < 4u; k++) if (shapes[k] != 0u) lastIdx = k;
                    for (uint32_t k = 0; k <= lastIdx; k++) {
                        if (shapes[k] == 0u) continue;
                        e_cmp32_val(b, 9u, shapes[k], 10u);
                        if (k < lastIdx) okBrs[nOk++] = e_bcond_raw(b, A64_EQ, 0);
                        else cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    }
                    for (uint32_t k = 0; k < nOk; k++) patch_b19_local(b, okBrs[k], b->len);
                    break;
                }
                case T2_GUARD_PROTO: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChObjectCell, proto));
                    e_cmp32_val(b, 9u, n->imm0, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_NOT_FROZEN: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr8(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_imm32(b, 10u, n->imm0);
                    e_tst32_reg(b, 9u, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_INLINE_CAP: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr16(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, aux));
                    e_cmp32_val(b, 9u, n->imm0, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_LO, 0), n->frameState);
                    break;
                }
                case T2_GUARD_CLOSURE_FN: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFDu, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    if (n->imm1 != 0u) {
                        e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, flags));
                        e_tst32_0x40(b, 10u); /* CH_FLAG_CLASS_CTOR */
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    }
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 10u, n->imm0, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_CLOSURE_ENV: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_mov32(b, 9u, s);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChClosureCell, env));
                    e_cmp32_val(b, 10u, n->imm0, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_GUARD_CL_NOPAD: {
                    e_imm32(b, 9u, n->imm0);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChClosureCell, pad));
                    cg_branch_deopt(&cg, b, 0u, e_cbnz32_raw(b, 10u, 0), n->frameState);
                    break;
                }
                case T2_GUARD_EQ_VAL: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_imm64(b, 9u, n->imm64);
                    e_cmp64(b, s, 9u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }
                case T2_UNBOX_F64: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    e_cmp64(b, s, R_TAGBASE);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_HS, 0), n->frameState);
                    e_fmov_d_x(b, dd, s);
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_UNBOX_I32: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_cmp64(b, s, R_TAGBASE);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_HS, 0), n->frameState);
                    e_fmov_d_x(b, 0u, s);
                    e_fjcvtzs(b, 10u, 0u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    if (d != 10u) e_mov32(b, d, 10u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_F64_TO_I32: {
                    uint32_t s = cg_read_fp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_fjcvtzs(b, d, s);
                    if (n->imm0 == 0u) {
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    }
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_I32_TO_F64: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    e_scvtf_d_w(b, dd, s);
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_U32_TO_F64: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    e_ucvtf_d_w(b, dd, s);
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_BOX_F64: {
                    uint32_t s = cg_read_fp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_fmov_x_d(b, d, s);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_BOX_I32: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_scvtf_d_w(b, 0u, s);
                    e_fmov_x_d(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_BOX_BOOL: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_imm64(b, 16u, CH_ETAG_FALSE);
                    e_and32_mask_bits(b, d, s, 1u);
                    e_orr64_reg(b, d, 16u, d);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_BOX_OBJ32: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_mov32(b, d, s);
                    e_movk64(b, d, 0xFFFEu, 3);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_TO_BOOL: {
                    uint8_t ity = f->nodes[n->in[0]].type;
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    if (ity == T2_TY_BOOL) {
                        uint32_t s = cg_read_gp(&cg, b, n->in[0], d);
                        if (s != d) e_mov32(b, d, s);
                    } else if (ity == T2_TY_OBJ32) {
                        e_movz32(b, d, 1u, 0);
                    } else if (ity == T2_TY_I32) {
                        uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                        e_cmp32_imm(b, s, 0u);
                        e_cset32(b, d, A64_NE);
                    } else if (ity == T2_TY_F64) {
                        uint32_t s = cg_read_fp(&cg, b, n->in[0], 0u);
                        e_fcmp0(b, s);
                        /* Truthy iff ordered && != 0.0 -> A64_MI || A64_GT (false on EQ or VS/NaN) */
                        e_cset32(b, d, A64_NE);
                        e_movz32(b, 10u, 0u, 0);
                        e_csel32(b, d, 10u, d, A64_VS);
                    } else {
                        /* ANY: fast path true/false/null/undef/obj/closure/num, cold toBool for strings/bigint */
                        uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                        e_cmp64(b, s, R_TAGBASE);
                        uint32_t brTagged = e_bcond_raw(b, A64_HS, 0);
                        e_fmov_d_x(b, 0u, s);
                        e_fcmp0(b, 0u);
                        e_cset32(b, d, A64_NE);
                        e_movz32(b, 10u, 0u, 0);
                        e_csel32(b, d, 10u, d, A64_VS);
                        uint32_t brDoneNum = e_b_raw(b, 0);

                        patch_b19_local(b, brTagged, b->len);
                        e_lsr64(b, 9u, s, 48u);
                        e_cmp32_val(b, 9u, 0xFFFEu, 10u);
                        uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp32_val(b, 9u, 0xFFFDu, 10u);
                        uint32_t brCl = e_bcond_raw(b, A64_EQ, 0);
                        e_imm64(b, 10u, CH_ETAG_TRUE);
                        e_cmp64(b, s, 10u);
                        uint32_t brTrue = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp64(b, s, R_UNDEF);
                        uint32_t brF1 = e_bcond_raw(b, A64_EQ, 0);
                        e_imm64(b, 10u, CH_ETAG_NULL);
                        e_cmp64(b, s, 10u);
                        uint32_t brF2 = e_bcond_raw(b, A64_EQ, 0);
                        e_imm64(b, 10u, CH_ETAG_FALSE);
                        e_cmp64(b, s, 10u);
                        uint32_t brF3 = e_bcond_raw(b, A64_EQ, 0);

                        /* Cold toBool (strings / BigInt: never allocates/GCs, preserve all caller-saved GP & FP regs) */
                        uint32_t coldTb = cb->len;
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, coldTb);
                        cg_save_cold_caller_regs(cb);
                        e_mov64(cb, 1u, s);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, toBool));
                        e_blr(cb, 16u);
                        e_mov32(cb, 16u, 0u);
                        cg_restore_cold_caller_regs(cb, 0);
                        e_mov32(cb, d, 16u);
                        uint32_t brTbBack = e_b_raw(cb, 0);

                        uint32_t tBlk = b->len;
                        patch_b19_local(b, brObj, tBlk);
                        patch_b19_local(b, brCl, tBlk);
                        patch_b19_local(b, brTrue, tBlk);
                        e_movz32(b, d, 1u, 0);
                        uint32_t brDoneT = e_b_raw(b, 0);

                        uint32_t fBlk = b->len;
                        patch_b19_local(b, brF1, fBlk);
                        patch_b19_local(b, brF2, fBlk);
                        patch_b19_local(b, brF3, fBlk);
                        e_movz32(b, d, 0u, 0);

                        uint32_t done = b->len;
                        patch_b26_local(b, brDoneNum, done);
                        patch_b26_local(b, brDoneT, done);
                        cg_fix(&cg, 1u, brTbBack, 0u, 2u, done);
                    }
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_NOT_BOOL: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_cmp32_imm(b, s, 0u);
                    e_cset32(b, d, A64_EQ);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_CTOR_RET: {
                    uint32_t rv = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t inst = cg_read_gp(&cg, b, n->in[1], 1u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_lsr64(b, 9u, rv, 48u);
                    e_cmp32_val(b, 9u, 0xFFFEu, 16u);
                    uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                    e_cmp32_val(b, 9u, 0xFFFDu, 16u);
                    uint32_t brCl = e_bcond_raw(b, A64_EQ, 0);
                    e_mov32(b, d, inst);
                    e_movk64(b, d, 0xFFFEu, 3);
                    uint32_t brDone = e_b_raw(b, 0);
                    patch_b19_local(b, brObj, b->len);
                    patch_b19_local(b, brCl, b->len);
                    if (d != rv) e_mov64(b, d, rv);
                    patch_b26_local(b, brDone, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_DEOPT: {
                    uint32_t stub = cg_get_deopt_stub(&cg, n->frameState);
                    cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, stub);
                    break;
                }

                /* ---- Arithmetic, Bitwise, Comparisons ---- */
                case T2_FADD: case T2_FSUB: case T2_FMUL: case T2_FDIV: {
                    uint32_t l = cg_read_fp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_fp(&cg, b, n->in[1], 1u);
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    if (n->op == T2_FADD) e_fadd(b, dd, l, r);
                    else if (n->op == T2_FSUB) e_fsub(b, dd, l, r);
                    else if (n->op == T2_FMUL) e_fmul(b, dd, l, r);
                    else e_fdiv(b, dd, l, r);
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_FNEG: case T2_FSQRT: case T2_FABS: case T2_FFLOOR: case T2_FCEIL: case T2_FTRUNC: {
                    uint32_t s = cg_read_fp(&cg, b, n->in[0], 0u);
                    uint32_t dd = cg_dst_fp(&cg, nid, 0u);
                    if (n->op == T2_FNEG) e_fneg(b, dd, s);
                    else if (n->op == T2_FSQRT) e_fsqrt(b, dd, s);
                    else if (n->op == T2_FABS) e_fabs(b, dd, s);
                    else if (n->op == T2_FFLOOR) e_frintm(b, dd, s);
                    else if (n->op == T2_FCEIL) e_frintp(b, dd, s);
                    else e_frintz(b, dd, s);
                    cg_finish_fp(&cg, b, nid, dd);
                    break;
                }
                case T2_BIT_AND: case T2_BIT_OR: case T2_BIT_XOR:
                case T2_SHL: case T2_SHR: case T2_USHR: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 10u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    if (n->op == T2_BIT_AND) e_and32_reg(b, d, l, r);
                    else if (n->op == T2_BIT_OR) e_orr32_reg(b, d, l, r);
                    else if (n->op == T2_BIT_XOR) e_eor32_reg(b, d, l, r);
                    else if (n->op == T2_SHL) e_lslv32(b, d, l, r);
                    else if (n->op == T2_SHR) e_asrv32(b, d, l, r);
                    else e_lsrv32(b, d, l, r);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_BIT_NOT: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_mvn32(b, d, s);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_FCMP: {
                    uint32_t l = cg_read_fp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_fp(&cg, b, n->in[1], 1u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_fcmp(b, l, r);
                    e_cset32(b, d, t2_fcmp_cond(n->imm0));
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_ICMP: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 10u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_cmp32(b, l, r);
                    e_cset32(b, d, t2_icmp_cond(n->imm0));
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_OCMP: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 10u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    e_cmp32(b, l, r);
                    uint32_t cond = (n->imm0 == CH_OP_NEQ || n->imm0 == CH_OP_STRICT_NEQ) ? A64_NE : A64_EQ;
                    e_cset32(b, d, cond);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_IS_NULLISH: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_cmp64(b, s, R_UNDEF);
                    uint32_t brN1 = e_bcond_raw(b, A64_EQ, 0);
                    e_imm64(b, 16u, CH_ETAG_NULL);
                    e_cmp64(b, s, 16u);
                    e_cset32(b, d, n->imm0 ? A64_NE : A64_EQ);
                    uint32_t brDone = e_b_raw(b, 0);
                    patch_b19_local(b, brN1, b->len);
                    e_movz32(b, d, n->imm0 ? 0u : 1u, 0);
                    patch_b26_local(b, brDone, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_ANY_STRICT_EQ: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 1u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    uint32_t coldEq = cb->len;
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    e_mov64(cb, 10u, l);
                    e_mov64(cb, 16u, r);
                    cg_safepoint_save(&cg, cb, &ss, 0u);
                    e_mov64(cb, 0u, R_VM);
                    e_imm32(cb, 1u, n->imm0 ? CH_OP_STRICT_NEQ : CH_OP_STRICT_EQ);
                    e_mov64(cb, 2u, 10u);
                    e_mov64(cb, 3u, 16u);
                    e_add64_imm(cb, 4u, R_SP, cg.scratch0Off);
                    e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, opCompare));
                    e_blr(cb, 16u);
                    cg_safepoint_unlink(&cg, cb, &ss);
                    cg_check_status(&cg, cb, 1u);
                    cg_safepoint_restore(&cg, cb, &ss);
                    e_ldr64(cb, 9u, R_SP, cg.scratch0Off);
                    e_and32_mask_bits(cb, d, 9u, 1u);
                    uint32_t brBack = e_b_raw(cb, 0);

                    /* Fast path: if both numbers -> fcmp; if neither is number/string/cell -> bit cmp */
                    e_cmp64(b, l, R_TAGBASE);
                    uint32_t brLTag = e_bcond_raw(b, A64_HS, 0);
                    e_cmp64(b, r, R_TAGBASE);
                    uint32_t brRTag = e_bcond_raw(b, A64_HS, 0);
                    e_fmov_d_x(b, 0u, l);
                    e_fmov_d_x(b, 1u, r);
                    e_fcmp(b, 0u, 1u);
                    e_cset32(b, d, n->imm0 ? A64_NE : A64_EQ);
                    uint32_t brDoneN = e_b_raw(b, 0);

                    patch_b19_local(b, brRTag, b->len);
                    e_movz32(b, d, n->imm0 ? 1u : 0u, 0);
                    uint32_t brDoneMix = e_b_raw(b, 0);

                    patch_b19_local(b, brLTag, b->len);
                    /* Same tagged 64-bit bits => always strictly equal (NaN < R_TAGBASE already went above!) */
                    e_cmp64(b, l, r);
                    uint32_t brSameBits = e_bcond_raw(b, A64_EQ, 0);
                    e_lsr64(b, 9u, l, 48u);
                    e_cmp32_val(b, 9u, 0xFFFCu, 10u); /* string */
                    uint32_t brNotStr = e_bcond_raw(b, A64_NE, 0);
                    /* Distinct string vs non-string => false; distinct strings of different byteLen => false! */
                    e_lsr64(b, 10u, r, 48u);
                    e_cmp32_val(b, 10u, 0xFFFCu, 16u);
                    uint32_t brDiff0 = e_bcond_raw(b, A64_NE, 0);
                    e_mov32(b, 9u, l);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 9u, 0), 1u, 1u, coldEq);
                    e_mov32(b, 10u, r);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 10u, 0), 1u, 1u, coldEq);
                    e_add64_uxtw(b, 16u, R_CAGE, 9u, 0);
                    e_ldr32(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_add64_uxtw(b, 16u, R_CAGE, 10u, 0);
                    e_ldr32(b, 10u, 16u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32(b, 9u, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldEq);
                    uint32_t brDiff1 = e_b_raw(b, 0);

                    patch_b19_local(b, brNotStr, b->len);
                    e_cmp32_val(b, 9u, 0xFFFFu, 10u); /* cell/bigint */
                    uint32_t brDiff2 = e_bcond_raw(b, A64_NE, 0);
                    e_lsr64(b, 10u, r, 48u);
                    e_cmp32_val(b, 10u, 0xFFFFu, 16u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldEq);

                    uint32_t diffBlk = b->len;
                    patch_b19_local(b, brDiff0, diffBlk);
                    patch_b26_local(b, brDiff1, diffBlk);
                    patch_b19_local(b, brDiff2, diffBlk);
                    e_movz32(b, d, n->imm0 ? 1u : 0u, 0);
                    uint32_t brDoneDiff = e_b_raw(b, 0);

                    patch_b19_local(b, brSameBits, b->len);
                    e_movz32(b, d, n->imm0 ? 0u : 1u, 0);

                    uint32_t done = b->len;
                    patch_b26_local(b, brDoneN, done);
                    patch_b26_local(b, brDoneMix, done);
                    patch_b26_local(b, brDoneDiff, done);
                    cg_fix(&cg, 1u, brBack, 0u, 2u, done);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_GENERIC_ADD: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 1u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t coldA = cb->len;
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    e_mov64(cb, 10u, l);
                    e_mov64(cb, 16u, r);
                    cg_safepoint_save(&cg, cb, &ss, 0u);
                    e_mov64(cb, 0u, R_VM);
                    e_mov64(cb, 1u, 10u);
                    e_mov64(cb, 2u, 16u);
                    e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                    e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, opAdd));
                    e_blr(cb, 16u);
                    cg_safepoint_unlink(&cg, cb, &ss);
                    cg_check_status(&cg, cb, 1u);
                    cg_safepoint_restore(&cg, cb, &ss);
                    e_ldr64(cb, d, R_SP, cg.scratch0Off);
                    uint32_t brBack = e_b_raw(cb, 0);

                    e_cmp64(b, l, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldA);
                    e_cmp64(b, r, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldA);
                    e_fmov_d_x(b, 0u, l);
                    e_fmov_d_x(b, 1u, r);
                    e_fadd(b, 0u, 0u, 1u);
                    e_fmov_x_d(b, d, 0u);
                    cg_fix(&cg, 1u, brBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_GENERIC_CONCAT3: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    cg_load_as_any(&cg, b, n->in[1], 16u);
                    cg_load_as_any(&cg, b, n->in[2], 1u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_str64(b, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    e_str64(b, 1u, R_SP, cg.rootSlotsOff + (ss.nGc + 2u) * 8u);
                    cg_safepoint_save(&cg, b, &ss, 3u);
                    e_mov64(b, 0u, R_VM);
                    e_ldr64(b, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    e_ldr64(b, 3u, R_SP, cg.rootSlotsOff + (ss.nGc + 2u) * 8u);
                    e_add64_imm(b, 4u, R_SP, cg.scratch0Off);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, concat3));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_GENERIC_BINOP: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    cg_load_as_any(&cg, b, n->in[1], 16u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_str64(b, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    cg_safepoint_save(&cg, b, &ss, 2u);
                    e_mov64(b, 0u, R_VM);
                    e_imm32(b, 1u, n->imm0);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_ldr64(b, 3u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    e_add64_imm(b, 4u, R_SP, cg.scratch0Off);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, opBinary));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_GENERIC_CMP: {
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    uint32_t coldCmp = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_imm32(cb, 1u, n->imm0);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 3u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_add64_imm(cb, 4u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, opCompare));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, 9u, R_SP, cg.scratch0Off);
                        e_and32_mask_bits(cb, d, 9u, 1u);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    /* Inline fast path: both numbers -> fcmp; for ==/!= both objects/closures -> cmp! */
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 1u);
                    if (n->imm0 == CH_OP_EQ || n->imm0 == CH_OP_NEQ) {
                        uint32_t cond = (n->imm0 == CH_OP_NEQ) ? A64_NE : A64_EQ;
                        e_cmp64(b, l, R_TAGBASE);
                        uint32_t brLTag = e_bcond_raw(b, A64_HS, 0);
                        e_cmp64(b, r, R_TAGBASE);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCmp);
                        e_fmov_d_x(b, 0u, l);
                        e_fmov_d_x(b, 1u, r);
                        e_fcmp(b, 0u, 1u);
                        e_cset32(b, d, cond);
                        uint32_t brDoneNum = e_b_raw(b, 0);

                        patch_b19_local(b, brLTag, b->len);
                        e_lsr64(b, 9u, l, 48u);
                        e_lsr64(b, 10u, r, 48u);
                        e_cmp32(b, 9u, 10u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCmp);
                        e_cmp32_val(b, 9u, 0xFFFEu, 16u); /* OBJECT */
                        uint32_t brObj = e_bcond_raw(b, A64_EQ, 0);
                        e_cmp32_val(b, 9u, 0xFFFDu, 16u); /* CLOSURE */
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldCmp);
                        patch_b19_local(b, brObj, b->len);
                        e_cmp64(b, l, r);
                        e_cset32(b, d, cond);

                        uint32_t doneCmp = b->len;
                        patch_b26_local(b, brDoneNum, doneCmp);
                        cg_fix(&cg, 1u, brColdBack, 0u, 2u, doneCmp);
                    } else {
                        e_cmp64(b, l, R_TAGBASE);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCmp);
                        e_cmp64(b, r, R_TAGBASE);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldCmp);
                        e_fmov_d_x(b, 0u, l);
                        e_fmov_d_x(b, 1u, r);
                        e_fcmp(b, 0u, 1u);
                        e_cset32(b, d, t2_fcmp_cond(n->imm0));
                        cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    }
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                /* ---- Objects, Properties, Globals, Upvalues, Arrays ---- */
                case T2_NEW_OBJ: {
                    uint32_t cap = n->imm0;
                    uint32_t objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)cap * 4u + 7u) & ~7u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t coldNew = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_safepoint_save(&cg, cb, &ss, 0u);
                        e_mov64(cb, 0u, R_VM);
                        e_imm32(cb, 1u, cap);
                        if (n->imm64 != 0u) {
                            e_imm64(cb, 2u, CH_PTAG_OBJECT | n->imm64);
                        } else if (n->in[0] != T2_NONE) {
                            cg_load_as_any(&cg, cb, n->in[0], 2u);
                        } else {
                            e_mov64(cb, 2u, R_UNDEF);
                        }
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, newObjectProto));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr32(cb, d, R_SP, cg.scratch0Off);
                        uint32_t brBack = e_b_raw(cb, 0);
                        (void)brBack;
                    }
                    uint32_t coldNewBackIdx = cb->len - 1u;

                    /* Inline nursery bump fast path (use w16 before cold branch so d never clobbers in[0]) */
                    e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldNew);
                    e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add32_imm(b, 9u, 16u, objSize);
                    e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9u, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldNew);
                    e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_mov32(b, d, 16u);
                    e_add64_uxtw(b, 16u, R_CAGE, d, 0);
                    /* Write ChCellHeader: kind=OBJECT(2), flags=vm->allocFlags, aux=cap, extra=initShape */
                    e_ldr8(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
                    e_lsl32(b, 9u, 9u, 8u);
                    e_orr32_2(b, 9u, 9u);
                    e_imm32(b, 10u, cap << 16);
                    e_orr32_reg(b, 9u, 9u, 10u);
                    if (n->imm1 != 0u) {
                        e_imm32(b, 10u, n->imm1);
                        e_orr64_lsl32(b, 9u, 9u, 10u);
                    }
                    e_str64(b, 9u, 16u, 0u);
                    /* Write overflow=0, proto */
                    if (n->imm64 != 0u) {
                        e_imm32(b, 10u, (uint32_t)n->imm64);
                    } else if (n->in[0] != T2_NONE) {
                        uint32_t pr = cg_read_gp(&cg, b, n->in[0], 10u);
                        e_mov32(b, 10u, pr);
                    } else {
                        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, objectProto));
                    }
                    e_orr64_lsl32(b, 9u, R_ZR, 10u); /* overflow=0 in low 32, proto in high 32 */
                    e_str64(b, 9u, 16u, 8u);
                    /* Fill inline slots with CH_SV_UNDEFINED pairs */
                    e_imm64(b, 9u, ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED);
                    for (uint32_t s = 0; s < cap; s += 2u) {
                        e_str64(b, 9u, 16u, (uint32_t)sizeof(ChObjectCell) + s * 4u);
                    }
                    cg_fix(&cg, 1u, coldNewBackIdx, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_SLOT: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChObjectCell) + n->imm0 * 4u);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_SLOT_F64: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_fp(&cg, nid, 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)sizeof(ChObjectCell) + n->imm0 * 4u);
                    e_and32_7(b, 10u, 9u);
                    e_cmp32_imm(b, 10u, CH_STAG_BOXED_DOUBLE);
                    uint32_t brNotBox = e_bcond_raw(b, A64_NE, 0);
                    e_and32_not7(b, 9u, 9u);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldrd(b, d, 9u, (uint32_t)offsetof(ChBoxedDoubleCell, value));
                    uint32_t brDone = e_b_raw(b, 0);
                    patch_b19_local(b, brNotBox, b->len);
                    e_cmp32_imm(b, 10u, CH_STAG_SMI);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_asr32(b, 9u, 9u, 3);
                    e_scvtf_d_w(b, d, 9u);
                    patch_b26_local(b, brDone, b->len);
                    cg_finish_fp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_SLOT_OBJ: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)sizeof(ChObjectCell) + n->imm0 * 4u);
                    e_and32_7(b, 9u, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_cbnz32_raw(b, 9u, 0), n->frameState);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 10u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
                    e_ldr8(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9u, CH_CELL_OBJECT);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    if (d != 10u) e_mov32(b, d, 10u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_OVF_SLOT: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_add64_uxtw(b, 9u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChObjectCell, overflow));
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChSmallValueArrayCell) + n->imm0 * 4u);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_HOLDER_SLOT: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_imm32(b, 9u, n->imm0);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    if ((n->imm1 & 0x80000000u) != 0u) {
                        e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChObjectCell, overflow));
                        e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                        e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChSmallValueArrayCell) + (n->imm1 & 0x7FFFFFFFu) * 4u);
                    } else {
                        e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChObjectCell) + n->imm1 * 4u);
                    }
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_CLOSURE_PROTO: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 10u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFDu, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 10u); /* CH_FLAG_NON_CTOR */
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChClosureCell, env));
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 10u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
                    e_ldr8(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9u, CH_CELL_OBJECT);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    if (d != 10u) e_mov32(b, d, 10u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_FN_OWN_SLOT: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFDu, 16u);
                    uint32_t brNotCl = e_bcond_raw(b, A64_NE, 0);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChClosureCell, pad));
                    uint32_t brHaveHolder = e_b_raw(b, 0);

                    patch_b19_local(b, brNotCl, b->len);
                    e_cmp32_val(b, 9u, 0xFFFEu, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10u, CH_CELL_NATIVE_FN);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 10u); /* CH_FLAG_JSI_HOST_FN */
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChNativeFnCell, hostId));

                    patch_b26_local(b, brHaveHolder, b->len);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10u, CH_CELL_OBJECT);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 10u, n->imm1, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr16(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, aux));
                    e_imm32(b, 16u, n->imm0);
                    e_cmp32(b, 16u, 10u);
                    uint32_t brOvf = e_bcond_raw(b, A64_HS, 0);
                    e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChObjectCell) + n->imm0 * 4u);
                    uint32_t brLoaded = e_b_raw(b, 0);
                    patch_b19_local(b, brOvf, b->len);
                    e_sub32_reg(b, 16u, 16u, 10u);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChObjectCell, overflow));
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 16u, 10u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_HS, 0), n->frameState);
                    e_add64_imm(b, 9u, 9u, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 0u, 9u, 16u);
                    patch_b26_local(b, brLoaded, b->len);
                    e_cmp32_imm(b, 0u, CH_SV_EMPTY);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_EQ, 0), n->frameState);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_GUARD_ARRAY_PROTO: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFEu, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10u, CH_CELL_ARRAY);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_imm32(b, 16u, CH_FLAG_ARRAY_HAS_PROPS);
                    e_tst32_reg(b, 10u, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChArrayCell, proto));
                    e_cmp32_val(b, 10u, n->imm0, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 10u, n->imm1, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    break;
                }

                case T2_GUARD_FN_PROTO: {
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_lsr64(b, 9u, s, 48u);
                    e_cmp32_val(b, 9u, 0xFFFDu, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    e_mov32(b, 9u, s);
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    if (n->imm64 == 0u) {
                        /* CH_PIC_CLOSURE_PROTO_INLINE: pad == 0, PLAIN_FN_PROTO, functionProto == imm0, shape == imm1 */
                        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChClosureCell, pad));
                        cg_branch_deopt(&cg, b, 0u, e_cbnz32_raw(b, 10u, 0), n->frameState);
                        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra)); /* fnId */
                        e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, numFuncs));
                        e_cmp32(b, 10u, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_HS, 0), n->frameState);
                        /* cfm = vm->funcs + fnId * 96 */
                        e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, funcs));
                        e_add64_lsl1(b, 16u, 10u, 10u);
                        jb_emit(b, 0x8B000000u | (5u << 10) | (16u << 16) | (9u << 5) | 9u);
                        e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChFuncMeta, pad0));
                        e_imm32(b, 16u, CH_FUNC_FLAG_PLAIN_FN_PROTO);
                        e_tst32_reg(b, 10u, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_EQ, 0), n->frameState);
                        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, functionProto));
                        e_cmp32_val(b, 10u, n->imm0, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                        e_add64_uxtw(b, 9u, R_CAGE, 10u, 0);
                        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                        e_cmp32_val(b, 10u, n->imm1, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    } else {
                        /* CH_PIC_FN_PROTO_INLINE: pad != 0, pad.kind == OBJECT, pad.shape == imm1, pad.proto == imm0 */
                        e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChClosureCell, pad));
                        cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                        e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                        e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 10u, CH_CELL_OBJECT);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                        e_cmp32_val(b, 10u, n->imm1, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                        e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChObjectCell, proto));
                        e_cmp32_val(b, 10u, n->imm0, 16u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    }
                    break;
                }

                case T2_STORE_SLOT:
                case T2_STORE_SLOT_ADD: {
                    uint8_t vty = f->nodes[n->in[1]].type;
                    /* Cold slow path for boxDouble OOM/gcStress: roots BOTH live-across values AND obj! */
                    uint32_t coldBox = cb->len;
                    uint32_t brBoxBack = 0;
                    int mayBox = (vty == T2_TY_F64 || vty == T2_TY_ANY || vty == T2_TY_I32);
                    if (mayBox) {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        /* Extra root slot at ss.nGc holds boxed `obj` so GC updates obj even if dead after store! */
                        e_mov32(cb, 9u, 0u); /* w0 holds objOff when branching to coldBox! */
                        e_movk64(cb, 9u, 0xFFFEu, 3);
                        e_str64(cb, 9u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 1u, R_SP, cg.scratch0Off + 8u); /* save double bits in scratch1 */
                        cg_safepoint_save(&cg, cb, &ss, 1u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldrd(cb, 0u, R_SP, cg.scratch0Off + 8u);
                        e_add64_imm(cb, 1u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, boxDouble));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr32(cb, 0u, R_SP, cg.rootSlotsOff + ss.nGc * 8u); /* reload possibly moved objOff! */
                        e_ldr32(cb, 10u, R_SP, cg.scratch0Off);               /* sv in w10 */
                        brBoxBack = e_b_raw(cb, 0);
                    }

                    /* Hot path: w0 = objOff, pack value into w10 */
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 0u);
                    if (o != 0u) e_mov32(b, 0u, o);
                    cg_pack_sv_w10(&cg, b, vty, n->in[1], coldBox, 0u);
                    if (mayBox) cg_fix(&cg, 1u, brBoxBack, 0u, 2u, b->len);

                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0);
                    if ((n->flags & T2F_NO_WB) == 0u) {
                        cg_emit_wb(&cg, b, 16u, 0u, 10u);
                    }
                    e_str32(b, 10u, 16u, (uint32_t)sizeof(ChObjectCell) + n->imm0 * 4u);
                    if (n->op == T2_STORE_SLOT_ADD) {
                        e_imm32(b, 9u, n->imm1);
                        e_str32(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, extra));
                    }
                    break;
                }

                case T2_LOAD_GLOBAL: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    int isOvf = (n->imm0 & 0x80000000u) != 0u;
                    int isLex = (n->imm0 & 0x40000000u) != 0u;
                    uint32_t slot = n->imm0 & 0x3FFFFFFFu;
                    e_ldr32(b, 9u, R_VM, isLex
                        ? (uint32_t)offsetof(ChVmState, globalLexEnv)
                        : (uint32_t)offsetof(ChVmState, globalObj));
                    cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_cmp32_val(b, 10u, n->imm1, 16u);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    if (isOvf) {
                        e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChObjectCell, overflow));
                        cg_branch_deopt(&cg, b, 0u, e_cbz32_raw(b, 9u, 0), n->frameState);
                        e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                        e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChSmallValueArrayCell) + slot * 4u);
                    } else {
                        e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChObjectCell) + slot * 4u);
                    }
                    if (isLex) {
                        e_cmp32_imm(b, 0u, CH_SV_EMPTY);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_EQ, 0), n->frameState);
                    }
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_GET_PROP_GENERIC: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    cg_safepoint_save(&cg, b, &ss, 1u);
                    e_mov64(b, 0u, R_VM);
                    e_mov64(b, 1u, R_FP);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_imm32(b, 3u, n->imm0);
                    e_imm64(b, 4u, n->imm64);
                    e_add64_imm(b, 5u, R_SP, cg.scratch0Off);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, getProp));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_SET_PROP_GENERIC: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    cg_load_as_any(&cg, b, n->in[1], 16u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_str64(b, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    cg_safepoint_save(&cg, b, &ss, 2u);
                    e_mov64(b, 0u, R_VM);
                    e_mov64(b, 1u, R_FP);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_imm32(b, 3u, n->imm0);
                    e_ldr64(b, 4u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    e_imm64(b, 5u, n->imm64);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, setProp));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    break;
                }
                case T2_GET_GLOBAL_GENERIC: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_safepoint_save(&cg, b, &ss, 0u);
                    e_mov64(b, 0u, R_VM);
                    e_imm32(b, 1u, n->imm0);
                    e_imm64(b, 2u, n->imm64);
                    e_add64_imm(b, 3u, R_SP, cg.scratch0Off);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, getGlobal));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }
                case T2_SET_GLOBAL_GENERIC: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    cg_safepoint_save(&cg, b, &ss, 1u);
                    e_mov64(b, 0u, R_VM);
                    e_imm32(b, 1u, n->imm0);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_imm64(b, 3u, n->imm64);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, setGlobal));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    break;
                }

                case T2_GET_LENGTH: {
                    uint32_t objR = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t coldLen = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        e_str64(cb, objR, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 1u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_add64_imm(cb, 2u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, getLength));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    /* Inline CH_CELL_ARRAY length fast path (zero call, zero ChRootBlock!) */
                    e_lsr64(b, 9u, objR, 48u);
                    e_cmp32_val(b, 9u, 0xFFFEu, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldLen);
                    e_mov32(b, 9u, objR);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 9u, 0), 1u, 1u, coldLen);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr8(b, 10u, 9u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10u, CH_CELL_ARRAY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldLen);
                    e_ldr32(b, 9u, 9u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_ucvtf_d_w(b, 0u, 9u);
                    e_fmov_x_d(b, d, 0u);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_GET_ELEM: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t coldGe = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, getElem));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    /* Inline CH_CELL_ARRAY (PACKED_SV & PACKED_DOUBLE) fast path! */
                    uint32_t objR = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint8_t kty = f->nodes[n->in[1]].type;
                    if (kty == T2_TY_I32) {
                        uint32_t kr = cg_read_gp(&cg, b, n->in[1], 10u);
                        e_mov32(b, 10u, kr);
                        e_cmp32_imm(b, 10u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldGe);
                    } else if (kty == T2_TY_F64) {
                        uint32_t kd = cg_read_fp(&cg, b, n->in[1], 0u);
                        e_fjcvtzs(b, 10u, kd);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldGe);
                        e_cmp32_imm(b, 10u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldGe);
                    } else {
                        uint32_t kr = cg_read_gp(&cg, b, n->in[1], 10u);
                        e_cmp64(b, kr, R_TAGBASE);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldGe);
                        e_fmov_d_x(b, 0u, kr);
                        e_fjcvtzs(b, 10u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldGe);
                        e_cmp32_imm(b, 10u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldGe);
                    }
                    /* w10 = non-negative int32 index */
                    e_lsr64(b, 16u, objR, 48u);
                    e_cmp32_val(b, 16u, 0xFFFEu, 1u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldGe);
                    e_mov32(b, 16u, objR);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 16u, 0), 1u, 1u, coldGe);
                    e_add64_uxtw(b, 16u, R_CAGE, 16u, 0);
                    e_ldr8(b, 1u, 16u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 1u, CH_CELL_ARRAY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldGe);
                    e_ldr32(b, 1u, 16u, (uint32_t)offsetof(ChArrayCell, storage));
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 1u, 0), 1u, 1u, coldGe);
                    e_add64_uxtw(b, 1u, R_CAGE, 1u, 0);
                    e_ldr32(b, 9u, 1u, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 10u, 9u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldGe);
                    e_ldr16(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, aux));
                    uint32_t brDbl = e_cbz32_raw(b, 9u, 0);
                    /* PACKED_SV (aux == 1) */
                    e_add64_imm(b, 1u, 1u, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 0u, 1u, 10u);
                    e_cmp32_imm(b, 0u, CH_SV_EMPTY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldGe);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    uint32_t brDoneSv = e_b_raw(b, 0);
                    /* PACKED_DOUBLE (aux == 0): check into x9 first so d never clobbers inputs on cold branch */
                    patch_b19_local(b, brDbl, b->len);
                    e_add64_imm(b, 1u, 1u, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_ldr64_idx(b, 9u, 1u, 10u);
                    e_cmp64(b, 9u, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldGe);
                    if (d != 9u) e_mov64(b, d, 9u);

                    uint32_t done = b->len;
                    patch_b26_local(b, brDoneSv, done);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, done);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_SET_ELEM: {
                    uint32_t coldSe = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        cg_load_as_any(&cg, cb, n->in[2], 1u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_str64(cb, 1u, R_SP, cg.rootSlotsOff + (ss.nGc + 2u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 3u);
                        e_mov64(cb, 0u, R_VM);
                        e_mov64(cb, 1u, R_FP);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 3u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_ldr64(cb, 4u, R_SP, cg.rootSlotsOff + (ss.nGc + 2u) * 8u);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, setElem));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    /* Inline CH_CELL_ARRAY (PACKED_DOUBLE & PACKED_SV non-hole) in-bounds fast path! */
                    uint8_t kty = f->nodes[n->in[1]].type;
                    if (kty == T2_TY_I32) {
                        uint32_t kr = cg_read_gp(&cg, b, n->in[1], 17u);
                        e_mov32(b, 17u, kr);
                        e_cmp32_imm(b, 17u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldSe);
                    } else if (kty == T2_TY_F64) {
                        uint32_t kd = cg_read_fp(&cg, b, n->in[1], 0u);
                        e_fjcvtzs(b, 17u, kd);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                        e_cmp32_imm(b, 17u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldSe);
                    } else {
                        uint32_t kr = cg_read_gp(&cg, b, n->in[1], 17u);
                        e_cmp64(b, kr, R_TAGBASE);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldSe);
                        e_fmov_d_x(b, 0u, kr);
                        e_fjcvtzs(b, 17u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                        e_cmp32_imm(b, 17u, 0u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_LT, 0), 1u, 1u, coldSe);
                    }
                    uint32_t objR = cg_read_gp(&cg, b, n->in[0], 9u);
                    e_lsr64(b, 16u, objR, 48u);
                    e_cmp32_val(b, 16u, 0xFFFEu, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                    e_mov32(b, 16u, objR);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 16u, 0), 1u, 1u, coldSe);
                    e_add64_uxtw(b, 16u, R_CAGE, 16u, 0);
                    e_ldr8(b, 10u, 16u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 10u, CH_CELL_ARRAY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                    e_ldr8(b, 10u, 16u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x30(b, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                    e_tst32_0x80(b, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldSe);
                    e_ldr32(b, 10u, 16u, (uint32_t)offsetof(ChCellHeader, extra)); /* arr.length */
                    e_cmp32(b, 17u, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldSe);
                    e_ldr32(b, 0u, 16u, (uint32_t)offsetof(ChArrayCell, storage));
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 0u, 0), 1u, 1u, coldSe);
                    e_ldr16(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, aux)); /* elemKind */
                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0); /* storPtr (w0 = storOff) */
                    e_ldr32(b, 10u, 16u, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 17u, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldSe);
                    uint32_t brIsSv = e_cbnz32_raw(b, 9u, 0);

                    /* PACKED_DOUBLE store */
                    cg_load_as_any(&cg, b, n->in[2], 1u);
                    e_cmp64(b, 1u, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldSe);
                    e_add64_imm(b, 16u, 16u, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_str64_idx(b, 1u, 16u, 17u);
                    uint32_t brDoneDbl = e_b_raw(b, 0);

                    /* PACKED_SV store (existing non-hole slot only) */
                    patch_b19_local(b, brIsSv, b->len);
                    e_add64_imm(b, 9u, 16u, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_ldr32_idx(b, 10u, 9u, 17u);
                    e_cmp32_imm(b, 10u, CH_SV_EMPTY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldSe);
                    e_str32(b, 17u, R_SP, cg.scratch0Off); /* stash idx across pack+wb */
                    cg_pack_sv_w10(&cg, b, f->nodes[n->in[2]].type, n->in[2], coldSe, 0u);
                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0); /* re-derive storPtr from w0 */
                    cg_emit_wb(&cg, b, 16u, 0u, 10u);
                    e_ldr32(b, 9u, R_SP, cg.scratch0Off);
                    e_add64_imm(b, 16u, 16u, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str32_idx(b, 10u, 16u, 9u);

                    uint32_t doneSe = b->len;
                    patch_b26_local(b, brDoneDbl, doneSe);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, doneSe);
                    break;
                }

                case T2_ARRAY_PUSH: {
                    int checkedMode = (n->imm0 != 0u);
                    uint32_t coldPush = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, arrayPush));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    uint32_t arrR = cg_read_gp(&cg, b, n->in[0], 17u);
                    if (!checkedMode) {
                        e_lsr64(b, 9u, arrR, 48u);
                        e_cmp32_val(b, 9u, 0xFFFEu, 10u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldPush);
                        e_mov32(b, 17u, arrR);
                        cg_fix(&cg, 0u, e_cbz32_raw(b, 17u, 0), 1u, 1u, coldPush);
                        e_add64_uxtw(b, 16u, R_CAGE, 17u, 0);
                        e_ldr8(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, kind));
                        e_cmp32_imm(b, 9u, CH_CELL_ARRAY);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldPush);
                        e_ldr8(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, flags));
                        e_tst32_0x30(b, 9u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldPush);
                        e_tst32_0x80(b, 9u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldPush);
                    } else {
                        /* T2_GUARD_ARRAY_PROTO already verified CH_CELL_ARRAY & !(flags & 0x80) */
                        e_mov32(b, 17u, arrR);
                        e_add64_uxtw(b, 16u, R_CAGE, 17u, 0);
                        e_ldr8(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, flags));
                        e_tst32_0x30(b, 9u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    }
                    e_ldr32(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, extra)); /* len */
                    if (checkedMode) {
                        e_imm32(b, 10u, 0xFFFFFFFFu);
                        e_cmp32(b, 9u, 10u);
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_EQ, 0), n->frameState);
                    }
                    e_ldr32(b, 0u, 16u, (uint32_t)offsetof(ChArrayCell, storage)); /* storOff */
                    if (checkedMode) {
                        uint32_t brHasStor = e_cbnz32_raw(b, 0u, 0);
                        cg_branch_deopt(&cg, b, 0u, e_cbnz32_raw(b, 9u, 0), n->frameState);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, coldPush);
                        patch_b19_local(b, brHasStor, b->len);
                    } else {
                        cg_fix(&cg, 0u, e_cbz32_raw(b, 0u, 0), 1u, 1u, coldPush);
                    }
                    e_add64_uxtw(b, 10u, R_CAGE, 0u, 0); /* storPtr */
                    e_ldr32(b, 1u, 10u, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_cmp32(b, 9u, 1u);
                    if (checkedMode) {
                        cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_NE, 0), n->frameState);
                    } else {
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldPush);
                    }
                    e_ldr32(b, 1u, 10u, (uint32_t)offsetof(ChCellHeader, extra)); /* cap */
                    e_cmp32(b, 9u, 1u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldPush);
                    e_ldr16(b, 1u, 16u, (uint32_t)offsetof(ChCellHeader, aux)); /* elemKind */
                    uint32_t brIsSv = e_cbnz32_raw(b, 1u, 0);

                    /* PACKED_DOUBLE push */
                    cg_load_as_any(&cg, b, n->in[1], 1u);
                    e_cmp64(b, 1u, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 1u, coldPush);
                    e_add64_imm(b, 17u, 10u, (uint32_t)sizeof(ChDoubleArrayCell));
                    e_str64_idx(b, 1u, 17u, 9u);
                    e_add32_imm(b, 9u, 9u, 1u);
                    e_str32(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, extra));
                    e_str32(b, 9u, 10u, (uint32_t)offsetof(ChDoubleArrayCell, len));
                    uint32_t brDoneD = e_b_raw(b, 0);

                    /* PACKED_SV push (w0 = storOff, w17 = arrOff, w9 = len) */
                    patch_b19_local(b, brIsSv, b->len);
                    e_str32(b, 17u, R_SP, cg.scratch0Off);
                    e_str32(b, 9u, R_SP, cg.scratch0Off + 4u);
                    cg_pack_sv_w10(&cg, b, f->nodes[n->in[1]].type, n->in[1], coldPush, 0u);
                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0); /* storPtr */
                    cg_emit_wb(&cg, b, 16u, 0u, 10u);
                    e_ldr32(b, 9u, R_SP, cg.scratch0Off + 4u); /* len */
                    e_add64_imm(b, 1u, 16u, (uint32_t)sizeof(ChSmallValueArrayCell));
                    e_str32_idx(b, 10u, 1u, 9u);
                    e_add32_imm(b, 9u, 9u, 1u);
                    e_str32(b, 9u, 16u, (uint32_t)offsetof(ChSmallValueArrayCell, len));
                    e_ldr32(b, 1u, R_SP, cg.scratch0Off); /* arrOff */
                    e_add64_uxtw(b, 1u, R_CAGE, 1u, 0);
                    e_str32(b, 9u, 1u, (uint32_t)offsetof(ChCellHeader, extra));

                    uint32_t donePush = b->len;
                    patch_b26_local(b, brDoneD, donePush);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, donePush);
                    break;
                }

                case T2_LOAD_STR: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    const ChFuncMeta *ofm = &vm->funcs[n->imm1];
                    uint32_t coldStr = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_safepoint_save(&cg, cb, &ss, 0u);
                        e_mov64(cb, 0u, R_VM);
                        /* Note: if inlined from another fn, loadStr uses fp->fnId; only safe for root or preloaded strPool! */
                        e_mov64(cb, 1u, R_FP);
                        e_imm32(cb, 2u, n->imm0);
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, loadStr));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brBack = cb->len - 1u;
                    if (ofm->strPool != NULL && n->imm0 < ofm->numStrings) {
                        e_imm64(b, 9u, (uint64_t)(uintptr_t)(ofm->strPool + n->imm0));
                        e_ldr64(b, d, 9u, 0u);
                        cg_fix(&cg, 0u, e_cbz64_raw(b, d, 0), 1u, 1u, coldStr);
                    } else {
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, coldStr);
                    }
                    cg_fix(&cg, 1u, brBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_GET_UPVAL: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    if (n->in[0] == T2_NONE) {
                        e_ldr32(b, 9u, R_FP, (uint32_t)offsetof(ChCallFrame, closure));
                    } else {
                        uint32_t cr = cg_read_gp(&cg, b, n->in[0], 9u);
                        e_mov32(b, 9u, cr);
                    }
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 0u, 9u, (uint32_t)sizeof(ChClosureCell) + n->imm0 * 4u);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_LOAD_CELL: {
                    uint32_t cr = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_mov32(b, 9u, cr);
                    e_add64_uxtw(b, 9u, R_CAGE, 9u, 0);
                    e_ldr32(b, 0u, 9u, (uint32_t)offsetof(ChUpvalCell, slot));
                    e_cmp32_imm(b, 0u, CH_SV_EMPTY);
                    cg_branch_deopt(&cg, b, 0u, e_bcond_raw(b, A64_EQ, 0), n->frameState);
                    cg_unpack_sv_x0(&cg, b, 0u);
                    if (d != 0u) e_mov64(b, d, 0u);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_STORE_CELL: {
                    uint32_t coldSc = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_imm32(cb, 3u, n->imm0);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, storeCell));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    uint32_t cr = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_mov32(b, 0u, cr);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 0u, 0), 1u, 1u, coldSc);
                    if (n->imm0 != 0u) {
                        e_add64_uxtw(b, 16u, R_CAGE, 0u, 0);
                        e_ldr32(b, 9u, 16u, (uint32_t)offsetof(ChUpvalCell, slot));
                        e_cmp32_imm(b, 9u, CH_SV_EMPTY);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldSc);
                    }
                    cg_pack_sv_w10(&cg, b, f->nodes[n->in[1]].type, n->in[1], coldSc, 0u);
                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0);
                    cg_emit_wb(&cg, b, 16u, 0u, 10u);
                    e_str32(b, 10u, 16u, (uint32_t)offsetof(ChUpvalCell, slot));
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    break;
                }

                case T2_SET_CL_UPVAL: {
                    uint32_t coldSu = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        cg_load_as_any(&cg, cb, n->in[1], 16u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_imm32(cb, 2u, n->imm0);
                        e_ldr64(cb, 3u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, setClUpval));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    uint32_t cr = cg_read_gp(&cg, b, n->in[0], 0u);
                    e_mov32(b, 0u, cr);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 0u, 0), 1u, 1u, coldSu);
                    cg_pack_sv_w10(&cg, b, f->nodes[n->in[1]].type, n->in[1], coldSu, 0u);
                    e_add64_uxtw(b, 16u, R_CAGE, 0u, 0);
                    cg_emit_wb(&cg, b, 16u, 0u, 10u);
                    e_str32(b, 10u, 16u, (uint32_t)sizeof(ChClosureCell) + n->imm0 * 4u);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    break;
                }

                case T2_SET_PROTO: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    cg_load_as_any(&cg, b, n->in[1], 16u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_str64(b, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    cg_safepoint_save(&cg, b, &ss, 2u);
                    e_mov64(b, 0u, R_VM);
                    e_ldr64(b, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, setProto));
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    break;
                }

                case T2_NEW_CELL: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t coldNc = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_load_as_any(&cg, cb, n->in[0], 10u);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 1u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_add64_imm(cb, 2u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, newCell));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    /* Inline nursery bump: reserve room for both ChUpvalCell (16B) & possible BoxedDouble (16B) */
                    e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                    cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldNc);
                    e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add32_imm(b, 9u, 16u, (uint32_t)(sizeof(ChUpvalCell) + sizeof(ChBoxedDoubleCell)));
                    e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                    e_cmp32(b, 9u, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldNc);
                    cg_pack_sv_w10(&cg, b, f->nodes[n->in[0]].type, n->in[0], coldNc, 0u);
                    e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add32_imm(b, 9u, 16u, (uint32_t)sizeof(ChUpvalCell));
                    e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                    e_add64_uxtw(b, 9u, R_CAGE, 16u, 0);
                    e_ldr8(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
                    e_lsl32(b, 1u, 1u, 8u);
                    e_add32_imm(b, 1u, 1u, CH_CELL_UPVAL_CELL);
                    e_str64(b, 1u, 9u, 0u);
                    e_str32(b, 10u, 9u, (uint32_t)offsetof(ChUpvalCell, slot));
                    e_str32(b, R_ZR, 9u, (uint32_t)offsetof(ChUpvalCell, pad));
                    e_mov32(b, d, 16u);
                    e_movk64(b, d, 0xFFFFu, 3);
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_NEW_CLOSURE: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t gfn = vm->funcs[n->imm1].closureBase + n->imm0;
                    uint32_t coldNcl = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_safepoint_save(&cg, cb, &ss, 0u);
                        e_mov64(cb, 0u, R_VM);
                        e_mov64(cb, 1u, R_FP);
                        e_imm32(cb, 2u, n->imm0);
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, newClosure));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    if ((gfn & CH_UNMAT_FN_BIT) == 0u && gfn < vm->numFuncs &&
                        (vm->funcs[gfn].pad0 & CH_FUNC_FLAG_PLAIN_FN_PROTO) != 0u &&
                        vm->funcs[gfn].numUpvalues <= 32u) {
                        uint32_t upv = vm->funcs[gfn].numUpvalues;
                        uint8_t clFlags = vm->funcs[gfn].closureFlags;
                        uint32_t clSize = (uint32_t)((sizeof(ChClosureCell) + (size_t)upv * 4u + 7u) & ~(size_t)7u);
                        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                        cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldNcl);
                        e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                        e_add32_imm(b, 9u, 16u, clSize);
                        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                        e_cmp32(b, 9u, 10u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldNcl);
                        e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                        e_add64_uxtw(b, 10u, R_CAGE, 16u, 0);
                        uint64_t hdrWord = (uint64_t)CH_CELL_CLOSURE | ((uint64_t)clFlags << 8) |
                                           ((uint64_t)upv << 16) | ((uint64_t)gfn << 32);
                        e_imm64(b, 1u, hdrWord);
                        e_str64(b, 1u, 10u, 0u);
                        e_ldr8(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
                        if (clFlags != 0u) {
                            e_imm32(b, 9u, (uint32_t)clFlags);
                            e_orr32_reg(b, 1u, 1u, 9u);
                        }
                        e_str8(b, 1u, 10u, 1u);
                        e_str64(b, R_ZR, 10u, 8u); /* env = 0, pad = 0 */
                        if (upv > 0u) {
                            uint64_t undef2 = ((uint64_t)CH_SV_UNDEFINED << 32) | (uint64_t)CH_SV_UNDEFINED;
                            e_imm64(b, 1u, undef2);
                            for (uint32_t u = 0; u < upv; u += 2u) {
                                e_str64(b, 1u, 10u, (uint32_t)sizeof(ChClosureCell) + u * 4u);
                            }
                        }
                        e_mov32(b, d, 16u);
                        e_movk64(b, d, 0xFFFDu, 3);
                    } else {
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, coldNcl);
                    }
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_NEW_ARRAY: {
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    uint32_t reqLen = n->imm0;
                    uint32_t ek = n->imm1;
                    uint32_t coldNa = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        cg_safepoint_save(&cg, cb, &ss, 0u);
                        e_mov64(cb, 0u, R_VM);
                        e_imm32(cb, 1u, reqLen);
                        e_imm32(cb, 2u, ek);
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, newArray));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, d, R_SP, cg.scratch0Off);
                        (void)e_b_raw(cb, 0);
                    }
                    uint32_t brColdBack = cb->len - 1u;

                    if (reqLen <= 16u && (ek == CH_ELEM_PACKED_DOUBLE || ek == CH_ELEM_PACKED_SV)) {
                        uint32_t cap = reqLen < 4u ? 4u : reqLen;
                        uint32_t arrSize = (uint32_t)sizeof(ChArrayCell);
                        uint32_t storSize = (ek == CH_ELEM_PACKED_DOUBLE)
                            ? (uint32_t)(sizeof(ChDoubleArrayCell) + (size_t)cap * 8u)
                            : (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
                        uint32_t totalSize = arrSize + storSize;
                        e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, gcStress));
                        cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldNa);
                        e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                        e_add32_imm(b, 9u, 16u, totalSize);
                        e_ldr32(b, 10u, R_VM, (uint32_t)offsetof(ChVmState, nurseryEnd));
                        e_cmp32(b, 9u, 10u);
                        cg_fix(&cg, 0u, e_bcond_raw(b, A64_HI, 0), 1u, 1u, coldNa);
                        e_str32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, nurseryPtr));
                        e_add64_uxtw(b, 10u, R_CAGE, 16u, 0);
                        e_add32_imm(b, 17u, 16u, arrSize);
                        uint64_t arrHdr = (uint64_t)CH_CELL_ARRAY | ((uint64_t)ek << 16);
                        e_imm64(b, 1u, arrHdr);
                        e_str64(b, 1u, 10u, 0u);
                        e_str32(b, 17u, 10u, (uint32_t)offsetof(ChArrayCell, storage));
                        e_ldr32(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, arrayProto));
                        e_str32(b, 1u, 10u, (uint32_t)offsetof(ChArrayCell, proto));
                        uint32_t storKind = (ek == CH_ELEM_PACKED_DOUBLE) ? CH_CELL_DOUBLE_ARRAY : CH_CELL_SV_ARRAY;
                        uint64_t storHdr = (uint64_t)storKind | ((uint64_t)cap << 32);
                        e_imm64(b, 1u, storHdr);
                        e_str64(b, 1u, 10u, arrSize);
                        e_ldr8(b, 1u, R_VM, (uint32_t)offsetof(ChVmState, allocFlags));
                        e_str8(b, 1u, 10u, 1u);
                        e_str8(b, 1u, 10u, arrSize + 1u);
                        e_str64(b, R_ZR, 10u, arrSize + 8u);
                        if (ek == CH_ELEM_PACKED_SV) {
                            uint64_t empty2 = ((uint64_t)CH_SV_EMPTY << 32) | (uint64_t)CH_SV_EMPTY;
                            e_imm64(b, 1u, empty2);
                            for (uint32_t s = 0; s < cap; s += 2u) {
                                e_str64(b, 1u, 10u, arrSize + (uint32_t)sizeof(ChSmallValueArrayCell) + s * 4u);
                            }
                        }
                        e_mov32(b, d, 16u);
                        e_movk64(b, d, 0xFFFEu, 3);
                    } else {
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 1u, coldNa);
                    }
                    cg_fix(&cg, 1u, brColdBack, 0u, 2u, b->len);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_INSTANCEOF: {
                    uint32_t l = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint32_t r = cg_read_gp(&cg, b, n->in[1], 1u);
                    uint32_t d = cg_dst_gp(&cg, nid, 9u);
                    uint32_t coldInst = cb->len;
                    {
                        T2SafeSave ss;
                        cg_safepoint_collect(&cg, nid, &ss);
                        e_mov64(cb, 10u, l);
                        e_mov64(cb, 16u, r);
                        e_str64(cb, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(cb, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        cg_safepoint_save(&cg, cb, &ss, 2u);
                        e_mov64(cb, 0u, R_VM);
                        e_ldr64(cb, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(cb, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_add64_imm(cb, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(cb, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, instanceOf));
                        e_blr(cb, 16u);
                        cg_safepoint_unlink(&cg, cb, &ss);
                        cg_check_status(&cg, cb, 1u);
                        cg_safepoint_restore(&cg, cb, &ss);
                        e_ldr64(cb, 9u, R_SP, cg.scratch0Off);
                        e_and32_mask_bits(cb, d, 9u, 1u);
                    }
                    uint32_t brBack = e_b_raw(cb, 0);

                    /* Fast inline instanceof (returns unboxed T2_TY_BOOL 0/1; uses only x9, x10, x16, x17!) */
                    e_ldr32(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, hasInstanceDefined));
                    cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldInst);
                    e_lsr64(b, 9u, r, 48u);
                    e_cmp32_val(b, 9u, 0xFFFDu, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldInst);
                    e_mov32(b, 9u, r);
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 9u, 0), 1u, 1u, coldInst);
                    e_add64_uxtw(b, 10u, R_CAGE, 9u, 0);
                    e_ldr8(b, 9u, 10u, (uint32_t)offsetof(ChCellHeader, flags));
                    e_tst32_0x80(b, 9u); /* CH_FLAG_NON_CTOR */
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldInst);
                    e_ldr32(b, 9u, 10u, (uint32_t)offsetof(ChClosureCell, pad));
                    cg_fix(&cg, 0u, e_cbnz32_raw(b, 9u, 0), 1u, 1u, coldInst);
                    e_ldr32(b, 17u, 10u, (uint32_t)offsetof(ChClosureCell, env)); /* w17 = targetProto */
                    cg_fix(&cg, 0u, e_cbz32_raw(b, 17u, 0), 1u, 1u, coldInst);

                    e_lsr64(b, 9u, l, 48u);
                    e_cmp32_val(b, 9u, 0xFFFEu, 10u);
                    uint32_t brIsObj = e_bcond_raw(b, A64_EQ, 0);
                    e_cmp32_val(b, 9u, 0xFFFDu, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 1u, coldInst);
                    uint32_t brFalse0 = e_b_raw(b, 0);

                    patch_b19_local(b, brIsObj, b->len);
                    e_mov32(b, 9u, l);
                    uint32_t brFalse1 = e_cbz32_raw(b, 9u, 0);
                    e_add64_uxtw(b, 10u, R_CAGE, 9u, 0);
                    e_ldr8(b, 16u, 10u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 16u, CH_CELL_OBJECT);
                    uint32_t brNotObjK = e_bcond_raw(b, A64_NE, 0);
                    e_ldr32(b, 9u, 10u, (uint32_t)offsetof(ChObjectCell, proto));
                    uint32_t brHaveP = e_b_raw(b, 0);

                    patch_b19_local(b, brNotObjK, b->len);
                    e_cmp32_imm(b, 16u, CH_CELL_ARRAY);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldInst);
                    e_ldr32(b, 9u, 10u, (uint32_t)offsetof(ChArrayCell, proto));

                    patch_b26_local(b, brHaveP, b->len);
                    /* Hop 1 */
                    e_cmp32(b, 9u, 17u);
                    uint32_t brTrue0 = e_bcond_raw(b, A64_EQ, 0);
                    uint32_t brFalse2 = e_cbz32_raw(b, 9u, 0);
                    e_ldr32(b, 16u, R_VM, (uint32_t)offsetof(ChVmState, objectProto));
                    e_cmp32(b, 9u, 16u);
                    uint32_t brFalse3 = e_bcond_raw(b, A64_EQ, 0);
                    /* Hop 2 (subclass prototype) */
                    e_add64_uxtw(b, 10u, R_CAGE, 9u, 0);
                    e_ldr8(b, 9u, 10u, (uint32_t)offsetof(ChCellHeader, kind));
                    e_cmp32_imm(b, 9u, CH_CELL_OBJECT);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldInst);
                    e_ldr32(b, 9u, 10u, (uint32_t)offsetof(ChObjectCell, proto));
                    e_cmp32(b, 9u, 17u);
                    uint32_t brTrue1 = e_bcond_raw(b, A64_EQ, 0);
                    uint32_t brFalse4 = e_cbz32_raw(b, 9u, 0);
                    e_cmp32(b, 9u, 16u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldInst);

                    uint32_t fBlk = b->len;
                    patch_b26_local(b, brFalse0, fBlk);
                    patch_b19_local(b, brFalse1, fBlk);
                    patch_b19_local(b, brFalse2, fBlk);
                    patch_b19_local(b, brFalse3, fBlk);
                    patch_b19_local(b, brFalse4, fBlk);
                    e_movz32(b, d, 0u, 0);
                    uint32_t brDoneF = e_b_raw(b, 0);

                    uint32_t tBlk = b->len;
                    patch_b19_local(b, brTrue0, tBlk);
                    patch_b19_local(b, brTrue1, tBlk);
                    e_movz32(b, d, 1u, 0);

                    uint32_t doneBlk = b->len;
                    patch_b26_local(b, brDoneF, doneBlk);
                    cg_fix(&cg, 1u, brBack, 0u, 2u, doneBlk);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_NEW_OBJ_BUF:
                case T2_NEW_ARR_BUF:
                case T2_SUPER_INIT: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    uint32_t extra = 0;
                    if (n->op == T2_SUPER_INIT) {
                        cg_load_as_any(&cg, b, n->in[0], 10u);
                        cg_load_as_any(&cg, b, n->in[1], 16u);
                        e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_str64(b, 16u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        extra = 2u;
                    }
                    cg_safepoint_save(&cg, b, &ss, extra);
                    e_mov64(b, 0u, R_VM);
                    if (n->op == T2_NEW_OBJ_BUF || n->op == T2_NEW_ARR_BUF) {
                        e_mov64(b, 1u, R_FP);
                        e_imm32(b, 2u, n->imm0);
                        e_add64_imm(b, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(b, 16u, R_HELPERS, (n->op == T2_NEW_OBJ_BUF)
                            ? (uint32_t)offsetof(ChJitHelpers, newObjBuf)
                            : (uint32_t)offsetof(ChJitHelpers, newArrBuf));
                    } else {
                        e_ldr64(b, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                        e_ldr64(b, 2u, R_SP, cg.rootSlotsOff + (ss.nGc + 1u) * 8u);
                        e_add64_imm(b, 3u, R_SP, cg.scratch0Off);
                        e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, superInit));
                    }
                    e_blr(b, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_TYPEOF: {
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    cg_safepoint_save(&cg, b, &ss, 1u);
                    e_mov64(b, 0u, R_VM);
                    e_ldr64(b, 1u, R_SP, cg.rootSlotsOff + ss.nGc * 8u);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, typeOf));
                    e_blr(b, 16u);
                    e_str64(b, 0u, R_SP, cg.scratch0Off);
                    cg_safepoint_unlink(&cg, b, &ss);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                /* ---- Calls & Constructors (shared fast JIT-to-JIT subroutines!) ---- */
                case T2_CALL:
                case T2_CONSTRUCT: {
                    uint32_t argc = n->imm0;
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    uint32_t baseSlot = ss.nGc;
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + baseSlot * 8u);
                    if (n->op == T2_CALL && n->in[1] != T2_NONE) cg_load_as_any(&cg, b, n->in[1], 10u);
                    else e_mov64(b, 10u, R_UNDEF);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + (baseSlot + 1u) * 8u);
                    for (uint32_t k = 0; k < argc; k++) {
                        cg_load_as_any(&cg, b, (uint16_t)f->extraPool[n->extraOff + k], 10u);
                        e_str64(b, 10u, R_SP, cg.rootSlotsOff + (baseSlot + 2u + k) * 8u);
                    }
                    cg_safepoint_save(&cg, b, &ss, 2u + argc);
                    e_add64_imm(b, 5u, R_SP, cg.rootSlotsOff + baseSlot * 8u);
                    e_imm32(b, 6u, argc);
                    if (n->op == T2_CALL) {
                        cg.usedCallSub = 1u;
                        cg_fix(&cg, 0u, e_bl_raw(b, 0), 0u, 9u, 0u);
                    } else {
                        cg.usedCtorSub = 1u;
                        cg_fix(&cg, 0u, e_bl_raw(b, 0), 0u, 10u, 0u);
                    }
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                case T2_CALL_METHOD: {
                    uint32_t argc = n->imm0;
                    T2SafeSave ss;
                    cg_safepoint_collect(&cg, nid, &ss);
                    uint32_t baseSlot = ss.nGc;
                    cg_load_as_any(&cg, b, n->in[0], 10u);
                    e_str64(b, 10u, R_SP, cg.rootSlotsOff + baseSlot * 8u);
                    for (uint32_t k = 0; k < argc; k++) {
                        cg_load_as_any(&cg, b, (uint16_t)f->extraPool[n->extraOff + k], 10u);
                        e_str64(b, 10u, R_SP, cg.rootSlotsOff + (baseSlot + 1u + k) * 8u);
                    }
                    cg_safepoint_save(&cg, b, &ss, 1u + argc);
                    e_mov64(b, 0u, R_VM);
                    e_mov64(b, 1u, R_FP);
                    e_imm32(b, 2u, vm->funcs[f->rootFnId].numRegs);
                    e_ldr64(b, 3u, R_SP, cg.rootSlotsOff + baseSlot * 8u);
                    e_imm32(b, 4u, n->imm1);
                    e_imm64(b, 5u, n->imm64);
                    e_add64_imm(b, 6u, R_SP, cg.rootSlotsOff + (baseSlot + 1u) * 8u);
                    e_imm32(b, 7u, argc);
                    /* 9th arg `outRet` goes on stack [sp, #0]! */
                    e_sub64_imm(b, R_SP, R_SP, 16u);
                    e_add64_imm(b, 9u, R_SP, 16u + cg.scratch0Off);
                    e_str64(b, 9u, R_SP, 0u);
                    e_ldr64(b, 16u, R_HELPERS, (uint32_t)offsetof(ChJitHelpers, callMethod));
                    e_blr(b, 16u);
                    e_add64_imm(b, R_SP, R_SP, 16u);
                    cg_safepoint_unlink(&cg, b, &ss);
                    /* Tail-return fast exit: when immediately followed by T2_RETURN(nid) with no live state! */
                    if (ss.nGc == 0u && ss.nNonGc == 0u && n->nextInBlock != T2_NONE &&
                        f->nodes[n->nextInBlock].op == T2_RETURN && f->nodes[n->nextInBlock].in[0] == nid) {
                        e_ldr64(b, 1u, R_SP, cg.scratch0Off);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                        break;
                    }
                    cg_check_status(&cg, b, 0u);
                    cg_safepoint_restore(&cg, b, &ss);
                    uint32_t d = cg_dst_gp(&cg, nid, 0u);
                    e_ldr64(b, d, R_SP, cg.scratch0Off);
                    cg_finish_gp(&cg, b, nid, d);
                    break;
                }

                /* ---- Backedge Fuel/Debug Check & Control Flow ---- */
                case T2_LOOP_CHECK: {
                    uint32_t coldLc = cb->len;
                    e_ldr64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, hasFuelLimit));
                    jb_emit(b, 0xF240853Fu); /* tst x9, #0x00000003FFFFFFFF */
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 1u, coldLc);

                    /* Cold: if (debugFlags & 3) -> deopt at loop header; else inline 64-bit fuel tick! */
                    e_ldr32(cb, 9u, R_VM, (uint32_t)offsetof(ChVmState, debugFlags));
                    e_tst32_0x03(cb, 9u);
                    cg_branch_deopt(&cg, cb, 1u, e_bcond_raw(cb, A64_NE, 0), n->frameState);
                    e_ldr64(cb, 9u, R_VM, (uint32_t)offsetof(ChVmState, fuelSpent));
                    e_add64_imm(cb, 9u, 9u, 1u);
                    e_str64(cb, 9u, R_VM, (uint32_t)offsetof(ChVmState, fuelSpent));
                    e_ldr64(cb, 9u, R_VM, (uint32_t)offsetof(ChVmState, fuelBudgetLeft));
                    jb_emit(cb, 0xF1000529u); /* subs x9, x9, #1 */
                    e_str64(cb, 9u, R_VM, (uint32_t)offsetof(ChVmState, fuelBudgetLeft));
                    uint32_t brFuelOk = e_bcond_raw(cb, A64_GT, 0);
                    e_movz32(cb, 0u, CH_DISPATCH_BUDGET, 0);
                    cg_fix(&cg, 1u, e_b_raw(cb, 0), 0u, 3u, 0u);
                    patch_b19_local(cb, brFuelOk, cb->len);
                    cg_fix(&cg, 1u, e_b_raw(cb, 0), 0u, 2u, b->len);
                    break;
                }

                case T2_JUMP: {
                    uint16_t tgt = (uint16_t)n->imm0;
                    cg_emit_phi_moves(&cg, b, blkId, tgt);
                    if (tgt != nextRpoBlk) {
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 0u, tgt);
                    }
                    break;
                }

                case T2_BRANCH: {
                    uint32_t condR = cg_read_gp(&cg, b, n->in[0], 9u);
                    uint16_t tBlk = (uint16_t)n->imm0;
                    uint16_t fBlk = (uint16_t)n->imm1;
                    /* Critical edges were split, so neither tBlk nor fBlk has PHIs with >1 pred! */
                    if (fBlk == nextRpoBlk) {
                        cg_fix(&cg, 0u, e_cbnz32_raw(b, condR, 0), 1u, 0u, tBlk);
                    } else if (tBlk == nextRpoBlk) {
                        cg_fix(&cg, 0u, e_cbz32_raw(b, condR, 0), 1u, 0u, fBlk);
                    } else {
                        cg_fix(&cg, 0u, e_cbnz32_raw(b, condR, 0), 1u, 0u, tBlk);
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 0u, fBlk);
                    }
                    break;
                }

                case T2_SWITCH_SHAPE: {
                    uint32_t o = cg_read_gp(&cg, b, n->in[0], 9u);
                    e_add64_uxtw(b, 16u, R_CAGE, o, 0);
                    e_ldr32(b, 9u, 16u, (uint32_t)offsetof(ChCellHeader, extra));
                    int loadedProto = 0;
                    for (uint32_t k = 0; k < n->imm1; k++) {
                        uint32_t sh = f->extraPool[n->extraOff + k * 3u];
                        uint32_t po = f->extraPool[n->extraOff + k * 3u + 1u];
                        uint16_t tb = (uint16_t)f->extraPool[n->extraOff + k * 3u + 2u];
                        if (po == 0u) {
                            e_cmp32_val(b, 9u, sh, 10u);
                            cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 0u, tb);
                        } else {
                            if (!loadedProto) {
                                e_ldr32(b, 1u, 16u, (uint32_t)offsetof(ChObjectCell, proto));
                                loadedProto = 1;
                            }
                            e_cmp32_val(b, 9u, sh, 10u);
                            uint32_t brNext = e_bcond_raw(b, A64_NE, 0);
                            e_cmp32_val(b, 1u, po, 10u);
                            cg_fix(&cg, 0u, e_bcond_raw(b, A64_EQ, 0), 1u, 0u, tb);
                            patch_b19_local(b, brNext, b->len);
                        }
                    }
                    cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 0u, (uint16_t)n->imm0);
                    break;
                }

                case T2_SWITCH_INT: {
                    /* Inline exact int32 range switch using fjcvtzs + 4-byte B jump table (-0.0 -> +0.0 first) */
                    uint32_t s = cg_read_gp(&cg, b, n->in[0], 0u);
                    uint16_t defBlk = (uint16_t)f->extraPool[n->extraOff + n->imm1];
                    e_cmp64(b, s, R_TAGBASE);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 0u, defBlk);
                    e_fmov_d_x(b, 0u, s);
                    e_fcmp0(b, 0u);
                    uint32_t brNonZ = e_bcond_raw(b, A64_NE, 0);
                    e_fmov_d_x(b, 0u, R_ZR);
                    patch_b19_local(b, brNonZ, b->len);
                    e_fjcvtzs(b, 9u, 0u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_NE, 0), 1u, 0u, defBlk);
                    e_imm32(b, 10u, n->imm0);
                    e_sub32_reg(b, 9u, 9u, 10u);
                    e_cmp32_val(b, 9u, n->imm1, 10u);
                    cg_fix(&cg, 0u, e_bcond_raw(b, A64_HS, 0), 1u, 0u, defBlk);
                    e_adr(b, 10u, 12);
                    e_add64_lsl2(b, 10u, 10u, 9u);
                    e_br(b, 10u);
                    for (uint32_t k = 0; k < n->imm1; k++) {
                        uint16_t tb = (uint16_t)f->extraPool[n->extraOff + k];
                        cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 0u, tb);
                    }
                    break;
                }

                case T2_RETURN: {
                    cg_load_as_any(&cg, b, n->in[0], 1u);
                    e_movz32(b, 0u, CH_DISPATCH_OK, 0);
                    cg_emit_epilogue(&cg, b);
                    break;
                }

                case T2_THROW: {
                    cg_load_as_any(&cg, b, n->in[0], 9u);
                    e_str64(b, 9u, R_VM, (uint32_t)offsetof(ChVmState, exception));
                    e_movz32(b, 0u, CH_DISPATCH_THROW, 0);
                    cg_fix(&cg, 0u, e_b_raw(b, 0), 0u, 3u, 0u);
                    break;
                }

                default:
                    cg.fail = 1;
                    break;
            }
        }
    }

    /* Shared hot epilogue + shared per-function pack/unpack/wb subroutines */
    cg.retEpilMainIdx = b->len;
    cg_emit_epilogue(&cg, b);
    cg_emit_shared_subroutines(&cg);

    int ok = 0;
    if (!cg.fail && !b->oom && !cb->oom) {
        T2DeoptMeta *meta = t2_build_deopt_meta(jst, &cg);
        if (meta != NULL) {
            uint64_t metaAddr = (uint64_t)(uintptr_t)meta;
            cb->words[cg.metaImmColdIdx + 0u] = 0xD2800000u | (0u << 21) | ((uint32_t)(metaAddr & 0xFFFFu) << 5) | 5u;
            cb->words[cg.metaImmColdIdx + 1u] = 0xF2800000u | (1u << 21) | ((uint32_t)((metaAddr >> 16) & 0xFFFFu) << 5) | 5u;
            cb->words[cg.metaImmColdIdx + 2u] = 0xF2800000u | (2u << 21) | ((uint32_t)((metaAddr >> 32) & 0xFFFFu) << 5) | 5u;
            cb->words[cg.metaImmColdIdx + 3u] = 0xF2800000u | (3u << 21) | ((uint32_t)((metaAddr >> 48) & 0xFFFFu) << 5) | 5u;

            uint32_t mainLen = b->len, coldLen = cb->len;
            uint8_t *committedCode = NULL;

#if defined(__APPLE__)
            {
                size_t hotAligned = (((size_t)mainLen * 4u) + 15u) & ~(size_t)15u;
                size_t coldAligned = (((size_t)coldLen * 4u) + 15u) & ~(size_t)15u;
                ChJitChunk *sChunk = NULL;
                uint8_t *mainDst = NULL, *coldDst = NULL;
                if (ch_jit_reserve_split(jst, hotAligned, coldAligned, &sChunk, &mainDst, &coldDst)) {
                    uint32_t *mBuf = (uint32_t *)malloc((size_t)mainLen * 4u);
                    uint32_t *cBuf = (uint32_t *)malloc((size_t)(coldLen ? coldLen : 1u) * 4u);
                    if (mBuf && cBuf) {
                        memcpy(mBuf, b->words, (size_t)mainLen * 4u);
                        if (coldLen) memcpy(cBuf, cb->words, (size_t)coldLen * 4u);
                        int32_t coldBaseWord = (int32_t)((coldDst - mainDst) >> 2);
                        int patchOk = 1;
                        for (uint32_t i = 0; i < cg.fixLen; i++) {
                            T2Fixup fx = cg.fixups[i];
                            int32_t srcW = (fx.srcStream == 0u) ? (int32_t)fx.srcIdx : (coldBaseWord + (int32_t)fx.srcIdx);
                            int32_t dstW = 0;
                            if (fx.tgtKind == 0u) dstW = (int32_t)cg.blkOff[fx.tgtId];
                            else if (fx.tgtKind == 1u) dstW = coldBaseWord + (int32_t)fx.tgtId;
                            else if (fx.tgtKind == 2u) dstW = (int32_t)fx.tgtId;
                            else if (fx.tgtKind == 3u) dstW = (int32_t)cg.retEpilMainIdx;
                            else if (fx.tgtKind == 4u) dstW = coldBaseWord + (int32_t)cg.deoptTrampColdIdx;
                            else if (fx.tgtKind == 5u) dstW = (int32_t)cg.unpackSubMainIdx;
                            else if (fx.tgtKind == 6u) dstW = (int32_t)cg.wbSubColdIdx;
                            else if (fx.tgtKind == 7u) dstW = (int32_t)cg.packAnySubMainIdx;
                            else if (fx.tgtKind == 8u) dstW = (int32_t)cg.packF64SubMainIdx;
                            else if (fx.tgtKind == 9u) dstW = (int32_t)cg.callSubMainIdx;
                            else if (fx.tgtKind == 10u) dstW = (int32_t)cg.ctorSubMainIdx;
                            else { patchOk = 0; break; }
                            int32_t disp = dstW - srcW;
                            uint32_t *slot = (fx.srcStream == 0u) ? &mBuf[fx.srcIdx] : &cBuf[fx.srcIdx];
                            if (fx.fixKind == 0u) {
                                if (disp < -(1 << 25) || disp >= (1 << 25)) { patchOk = 0; break; }
                                *slot = (*slot & ~0x03FFFFFFu) | ((uint32_t)disp & 0x03FFFFFFu);
                            } else {
                                if (disp < -(1 << 18) || disp >= (1 << 18)) { patchOk = 0; break; }
                                *slot = (*slot & ~((uint32_t)0x7FFFFu << 5)) | (((uint32_t)disp & 0x7FFFFu) << 5);
                            }
                        }
                        if (patchOk) {
                            pthread_jit_write_protect_np(0);
                            memcpy(mainDst, mBuf, (size_t)mainLen * 4u);
                            if (coldLen) memcpy(coldDst, cBuf, (size_t)coldLen * 4u);
                            pthread_jit_write_protect_np(1);
                            sys_icache_invalidate(mainDst, (size_t)mainLen * 4u);
                            if (coldLen) sys_icache_invalidate(coldDst, (size_t)coldLen * 4u);
                            sChunk->hotUsed += hotAligned;
                            sChunk->coldUsed += coldAligned;
                            committedCode = mainDst;
                        }
                    }
                    free(mBuf);
                    free(cBuf);
                }
            }
#endif
            if (committedCode == NULL) {
                uint32_t tot = mainLen + coldLen;
                uint32_t *all = (uint32_t *)malloc((size_t)tot * 4u);
                if (all) {
                    memcpy(all, b->words, (size_t)mainLen * 4u);
                    if (coldLen) memcpy(all + mainLen, cb->words, (size_t)coldLen * 4u);
                    int patchOk = 1;
                    for (uint32_t i = 0; i < cg.fixLen; i++) {
                        T2Fixup fx = cg.fixups[i];
                        int32_t srcW = (fx.srcStream == 0u) ? (int32_t)fx.srcIdx : (int32_t)(mainLen + fx.srcIdx);
                        int32_t dstW = 0;
                        if (fx.tgtKind == 0u) dstW = (int32_t)cg.blkOff[fx.tgtId];
                        else if (fx.tgtKind == 1u) dstW = (int32_t)(mainLen + fx.tgtId);
                        else if (fx.tgtKind == 2u) dstW = (int32_t)fx.tgtId;
                        else if (fx.tgtKind == 3u) dstW = (int32_t)cg.retEpilMainIdx;
                        else if (fx.tgtKind == 4u) dstW = (int32_t)(mainLen + cg.deoptTrampColdIdx);
                        else if (fx.tgtKind == 5u) dstW = (int32_t)cg.unpackSubMainIdx;
                        else if (fx.tgtKind == 6u) dstW = (int32_t)cg.wbSubColdIdx;
                        else if (fx.tgtKind == 7u) dstW = (int32_t)cg.packAnySubMainIdx;
                        else if (fx.tgtKind == 8u) dstW = (int32_t)cg.packF64SubMainIdx;
                        else if (fx.tgtKind == 9u) dstW = (int32_t)cg.callSubMainIdx;
                        else if (fx.tgtKind == 10u) dstW = (int32_t)cg.ctorSubMainIdx;
                        else { patchOk = 0; break; }
                        int32_t disp = dstW - srcW;
                        if (fx.fixKind == 0u) {
                            if (disp < -(1 << 25) || disp >= (1 << 25)) { patchOk = 0; break; }
                            all[srcW] = (all[srcW] & ~0x03FFFFFFu) | ((uint32_t)disp & 0x03FFFFFFu);
                        } else {
                            if (disp < -(1 << 18) || disp >= (1 << 18)) { patchOk = 0; break; }
                            all[srcW] = (all[srcW] & ~((uint32_t)0x7FFFFu << 5)) | (((uint32_t)disp & 0x7FFFFu) << 5);
                        }
                    }
                    if (patchOk) {
                        committedCode = ch_jit_commit_code(jst, all, tot, NULL, 0u);
                    }
                    free(all);
                }
            }

            if (committedCode != NULL) {
                meta->t2CodePtr = committedCode;
                ChFuncMeta *fm = &vm->funcs[f->rootFnId];
                ChAotFn t2Fn = NULL;
                memcpy(&t2Fn, &committedCode, sizeof(t2Fn));
                fm->aotFn = t2Fn;
                fm->pad0 |= (uint8_t)CH_FUNC_FLAG_JIT;
                if (ch_jit_ensure_meta(jst, f->rootFnId)) {
                    jst->t2State[f->rootFnId] = CH_T2_STATE_ACTIVE;
                    if (jst->t1CodePtr[f->rootFnId] != NULL) {
                        ch_jit_patch_entry_jmp(jst->t1CodePtr[f->rootFnId], committedCode);
                    }
                }
                jst->t2CompiledCount++;
                ok = 1;
            }
        }
    }

    free(cg.fixups);
    jb_free(&cg.mainB);
    jb_free(&cg.coldB);
    return ok;
}

int32_t chamois_jit_tier2_compile(ChVmState *vm, uint32_t fnId) {
    if (!vm || !vm->jitEnabled || !vm->jitState || fnId >= vm->numFuncs) return 0;
    if ((vm->debugFlags & CH_DEBUG_FLAG_DEBUGGER) != 0u) return 0;
    ChJitState *jst = (ChJitState *)vm->jitState;
    if (jst->compileDepth != 0u) return 0;
    const ChFuncMeta *fm = &vm->funcs[fnId];
    if (fm->code == NULL || fm->codeLen == 0u || fm->codeLen > 600u) return 0;
    if (fm->numRegs == 0u || fm->numRegs > T2_MAX_REGS_FN) return 0;
    if ((fm->pad0 & CH_FUNC_FLAG_COLD) != 0u) return 0;
    if (fm->numIcs > 0u && fm->ics == NULL) return 0;

    uint32_t *canon = (uint32_t *)malloc((size_t)fm->codeLen * 4u);
    uint64_t *liveIn = (uint64_t *)calloc(fm->codeLen, sizeof(uint64_t));
    uint8_t  *isTarget = (uint8_t *)calloc(fm->codeLen, 1u);
    uint16_t *pcToBlock = (uint16_t *)malloc((size_t)fm->codeLen * sizeof(uint16_t));
    T2FrameBuilder *fb = (T2FrameBuilder *)calloc(1, sizeof(T2FrameBuilder));
    T2Func *f = t2_func_alloc(vm, fnId);
    uint16_t *nodePos = (uint16_t *)malloc(T2_MAX_NODES * sizeof(uint16_t));
    if (!canon || !liveIn || !isTarget || !pcToBlock || !fb || !f || !nodePos) {
        free(canon); free(liveIn); free(isTarget); free(pcToBlock); free(fb); t2_func_free(f); free(nodePos);
        return 0;
    }

    chamois_interp_unfuse_copy(fm->code, canon, fm->codeLen);
    /* Verify no unsupported root opcodes */
    int unsupported = 0;
    for (uint32_t pc = 0; pc < fm->codeLen; ) {
        uint32_t w = canon[pc];
        uint32_t op = w & 0xFFu;
        if (op == CH_OP_ENTER_TRY || op == CH_OP_LEAVE_TRY ||
            op == CH_OP_LOAD_ARGUMENTS || op == CH_OP_SWITCH_STR) {
            unsupported = 1; break;
        }
        pc += ch_insn_word_count(w);
    }
    if (unsupported || !t2_compute_bc_liveness(canon, fm->codeLen, fm->numRegs, liveIn, isTarget)) {
        free(canon); free(liveIn); free(isTarget); free(pcToBlock); free(fb); t2_func_free(f); free(nodePos);
        return 0;
    }

    fb->varDefs = (uint16_t *)malloc((size_t)T2_MAX_BLOCKS * T2_MAX_REGS_FN * sizeof(uint16_t));
    if (!fb->varDefs) {
        free(canon); free(liveIn); free(isTarget); free(pcToBlock); free(fb); t2_func_free(f); free(nodePos);
        return 0;
    }
    memset(fb->varDefs, 0xFF, (size_t)T2_MAX_BLOCKS * T2_MAX_REGS_FN * sizeof(uint16_t));
    memset(fb->bypassPred, 0xFF, sizeof(fb->bypassPred));

    jst->compileDepth++;

    fb->f = f;
    fb->vm = vm;
    fb->fnId = fnId;
    fb->fm = fm;
    fb->canon = canon;
    fb->codeLen = fm->codeLen;
    fb->numRegs = fm->numRegs;
    fb->liveIn = liveIn;
    fb->isTarget = isTarget;
    fb->pcToBlock = pcToBlock;
    fb->inlineDepth = 0u;
    fb->inlineStack[0] = fnId;
    fb->parentFs = T2_NONE;
    fb->thisValNode = T2_NONE;
    fb->closureNode = T2_NONE;
    fb->newTargetNode = T2_NONE;
    fb->curBlock = t2_new_block(f); /* block 0 = entry */
    fb->constUndef = t2_emit(f, 0u, T2_CONST_ANY, T2_TY_ANY, 0u, T2_NONE);
    f->nodes[fb->constUndef].imm64 = CH_ETAG_UNDEFINED;

    int32_t ok = 0;
    if (t2_build_frame_ir(fb, NULL, 0u) && !f->fail) {
        t2_resolve_phi_types(f);
        t2_analyze_cfg(f);
        t2_simplify(f);
        t2_escape_and_sra(f);
        t2_simplify(f);
        t2_gvn_load_elim(f);
        t2_simplify(f);
        t2_merge_blocks(f);
        t2_gvn_load_elim(f);
        t2_simplify(f);
        t2_licm(f);
        t2_fuse_typed_loads(f);
        t2_dce(f);
        t2_split_critical_edges(f);
        uint64_t *blkLiveOut = NULL;
        t2_regalloc(f, nodePos, &blkLiveOut);
        if (!f->fail) {
            ok = t2_codegen_and_commit(vm, jst, f, nodePos, blkLiveOut);
        }
        free(blkLiveOut);
    }

    jst->compileDepth--;
    free(fb->varDefs);
    free(canon);
    free(liveIn);
    free(isTarget);
    free(pcToBlock);
    free(fb);
    t2_func_free(f);
    free(nodePos);
    return ok;
}

#endif /* CH_JIT_ACTIVE */
