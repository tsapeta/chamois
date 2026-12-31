/*
 * The run-time part of the call trees of AOT code: the tables that say which objects a tree knows, and the exits into
 * the interpreter. See the section "Call trees of AOT code" in include/DispatchABI.h.
 */
// @ref LLP 0004#call-trees -- why the tables belong to the VM, and when they are empty again

#include "include/DispatchABI.h"
#include "include/ShapeStore.h"

#include <stdlib.h>
#include <string.h>

/* No object has this prototype and no object has this header. */
#define CH_TREE_NO_PROTO  UINT32_MAX
#define CH_TREE_NO_HEADER UINT64_MAX
#define CH_TREE_LEX_BIT   0x80000000u

static void ch_tree_clear(ChTree *tree, const ChTreeSpec *spec) {
    for (uint32_t i = 0; i < spec->classCount; i++) {
        tree->classes[i] = (ChTreeClass){ CH_TREE_NO_HEADER, CH_TREE_NO_HEADER, CH_TREE_NO_PROTO, 0u };
    }
    tree->globalShape = UINT32_MAX;
    tree->lexShape = UINT32_MAX;
}

static ChTree *ch_tree_find(ChVmState *vm, const ChTreeSpec *spec, uint32_t fnId) {
    struct ChTrees *trees = vm->callTrees;
    if (__builtin_expect(trees == NULL || fnId >= trees->count, 0)) {
        const uint32_t old = trees != NULL ? trees->count : 0u, count = vm->numFuncs > fnId ? vm->numFuncs : fnId + 1u;
        trees = (struct ChTrees *)realloc(trees, sizeof(struct ChTrees) + (size_t)count * sizeof(ChTree *));
        if (trees == NULL) return NULL;
        if (old == 0u) {
            trees->used = 0u;
            trees->functions = NULL;
        }
        memset(trees->byFunction + old, 0, (size_t)(count - old) * sizeof(ChTree *));
        trees->count = count;
        vm->callTrees = trees;
    }
    ChTree *tree = trees->byFunction[fnId];
    while (tree != NULL && tree->spec != spec) tree = tree->sibling;
    if (__builtin_expect(tree != NULL, 1)) return tree;

    if (trees->byFunction[fnId] == NULL && (trees->used & 31u) == 0u) {
        uint32_t *functions = (uint32_t *)realloc(trees->functions, (size_t)(trees->used + 32u) * 4u);
        if (functions == NULL) return NULL;
        trees->functions = functions;
    }
    const size_t words = (size_t)spec->wordCount + spec->globalCount;
    tree = (ChTree *)calloc(1, sizeof(ChTree) + spec->classCount * sizeof(ChTreeClass) + words * 4u);
    if (tree == NULL) return NULL;
    tree->spec = spec;
    tree->baseFn = fnId - spec->fnId;
    tree->sibling = trees->byFunction[fnId];
    if (tree->sibling == NULL) trees->functions[trees->used++] = fnId;
    trees->byFunction[fnId] = tree;
    return tree;
}

/* A rollback calls this too: a function id can belong to a different module after it. */
void chamois_trees_free(ChVmState *vm) {
    struct ChTrees *const trees = vm->callTrees;
    if (trees == NULL) return;
    for (uint32_t i = 0; i < trees->used; i++) {
        for (ChTree *tree = trees->byFunction[trees->functions[i]], *next; tree != NULL; tree = next) {
            next = tree->sibling;
            free(tree);
        }
    }
    free(trees->functions);
    free(trees);
    vm->callTrees = NULL;
}

void chamois_trees_statistics(const ChVmState *vm, ChTreeStatistics *out) {
    *out = (ChTreeStatistics){ 0 };
    const struct ChTrees *const trees = vm->callTrees;
    for (uint32_t i = 0; trees != NULL && i < trees->used; i++) {
        for (const ChTree *tree = trees->byFunction[trees->functions[i]]; tree != NULL; tree = tree->sibling) {
            out->trees++;
            out->runs += tree->runs;
            out->exits += tree->exits;
            out->steps += tree->steps;
        }
    }
}

/* The interpreter can continue in the function, and the function belongs to the current realm. */
static inline int ch_tree_function_is_ready(const ChVmState *vm, uint32_t fnId) {
    return fnId < vm->numFuncs && vm->funcs[fnId].pad1 == (uint16_t)vm->padFast && vm->funcs[fnId].code != NULL;
}

/* The atom of a name of the module. A name that no code used yet gets its atom here. */
static inline uint32_t ch_tree_atom(ChVmState *vm, uint32_t fnId, uint32_t atomIdx) {
    const ChFuncMeta *const fm = &vm->funcs[fnId];
    if (atomIdx >= fm->atomMapCount) return 0u;
    const uint32_t atom = fm->atomMap[atomIdx];
    return __builtin_expect(atom != 0u, 1) ? atom : vm->ops.moduleAtom(vm, fnId, atomIdx);
}

/* The slot of a data property of a shared shape, or UINT32_MAX. */
static uint32_t ch_tree_slot(const ChVmState *vm, const ChShapeDesc *shape, uint32_t atom, uint32_t attrs) {
    if (atom == 0u) return UINT32_MAX;
    const ChPropEntry *prop = ch_shape_find(vm->shapeStore, shape, atom);
    return prop != NULL && (prop->attrs & attrs) == attrs ? prop->slot : UINT32_MAX;
}

/* The value in a slot of an object, or CH_SV_EMPTY when the slot has a getter, a setter, or no value. */
static uint32_t ch_tree_slot_value(const uint8_t *cage, uint32_t off, uint32_t slot) {
    ChObjectCell cell;
    memcpy(&cell, cage + off, sizeof(cell));
    uint32_t sv;
    if (slot < cell.header.aux) {
        sv = ch_tree_load(cage, off + (uint32_t)sizeof(ChObjectCell) + slot * 4u);
    } else {
        const uint32_t i = slot - cell.header.aux;
        if (cell.overflow == 0u || i >= ch_tree_load(cage, cell.overflow + (uint32_t)offsetof(ChSmallValueArrayCell, len))) return CH_SV_EMPTY;
        sv = ch_tree_load(cage, cell.overflow + (uint32_t)sizeof(ChSmallValueArrayCell) + i * 4u);
    }
    if ((sv & CH_STAG_MASK) == CH_STAG_OBJECT && (sv == 0u || cage[sv] == CH_CELL_ACCESSOR)) return CH_SV_EMPTY;
    return sv;
}

static uint32_t ch_tree_object_shape(const uint8_t *cage, uint32_t off) {
    return off == 0u ? UINT32_MAX : ch_tree_load(cage, off + (uint32_t)offsetof(ChCellHeader, extra));
}

/* Finds the places of all globals. */
static int ch_tree_find_globals(ChVmState *vm, ChTree *tree, const ChTreeSpec *spec, uint32_t fnId) {
    const ChShapeDesc *shape = ch_shape_desc(vm->shapeStore, tree->globalShape);
    const ChShapeDesc *lexShape = vm->globalLexEnv != 0u ? ch_shape_desc(vm->shapeStore, tree->lexShape) : NULL;
    if (shape == NULL || (vm->globalLexEnv != 0u && lexShape == NULL)) return 0;
    uint32_t *const places = CH_TREE_WORDS(tree, spec->classCount) + spec->wordCount;
    for (uint32_t i = 0; i < spec->globalCount; i++) {
        const uint32_t atom = ch_tree_atom(vm, fnId, spec->globals[i]);
        uint32_t place = lexShape != NULL ? ch_tree_slot(vm, lexShape, atom, 0u) : UINT32_MAX;
        if (place != UINT32_MAX) {
            place |= CH_TREE_LEX_BIT;
        } else {
            place = ch_tree_slot(vm, shape, atom, 0u);
            if (place == UINT32_MAX) return 0;
        }
        places[i] = place;
    }
    return 1;
}

/* Prepares a run of the tree of a loop of function `fnId`: checks that the tables are valid, and gives the values of the
 * globals. Returns NULL when the general code must run. */
struct ChTree *chamois_tree_enter(ChVmState *vm, const struct ChTreeSpec *spec, uint32_t fnId, uint32_t *globals) {
    if (vm->hasFuelLimit != 0u || ch_tree_must_stop(vm) || vm->shapeStore == NULL) return NULL;
    ChTree *const tree = ch_tree_find(vm, spec, fnId);
    if (tree == NULL) return NULL;
    if (__builtin_expect(tree->epoch != vm->picEpoch || tree->realm != vm->padFast, 0)) {
        for (uint32_t i = 0; i < spec->functionCount; i++) {
            if (!ch_tree_function_is_ready(vm, tree->baseFn + spec->functions[i])) return NULL;
        }
        ch_tree_clear(tree, spec);
        tree->epoch = vm->picEpoch;
        tree->realm = vm->padFast;
        /* Prototypes that change all the time: the work for the tables takes more time than the tree saves. */
        if (++tree->resets > 64u && tree->resets > tree->runs / 4u && spec->testsExits == 0u) {
            ch_tree_turn_off(spec);
            return NULL;
        }
    }
    if (spec->globalCount != 0u) {
        const uint8_t *const cage = vm->cageBase;
        const uint32_t globalShape = ch_tree_object_shape(cage, vm->globalObj);
        const uint32_t lexShape = ch_tree_object_shape(cage, vm->globalLexEnv);
        if (tree->globalShape != globalShape || tree->lexShape != lexShape) {
            tree->globalShape = globalShape;
            tree->lexShape = lexShape;
            if (!ch_tree_find_globals(vm, tree, spec, fnId)) {
                tree->globalShape = UINT32_MAX;
                return NULL;
            }
        }
        const uint32_t *const places = CH_TREE_WORDS(tree, spec->classCount) + spec->wordCount;
        for (uint32_t i = 0; i < spec->globalCount; i++) {
            const uint32_t holder = (places[i] & CH_TREE_LEX_BIT) != 0u ? vm->globalLexEnv : vm->globalObj;
            const uint32_t sv = ch_tree_slot_value(cage, holder, places[i] & ~CH_TREE_LEX_BIT);
            if (sv == CH_SV_EMPTY) return NULL;
            globals[i] = sv;
        }
    }
    if (__builtin_expect(++tree->runs == UINT32_MAX, 0)) {
        tree->runs /= 2u;
        tree->resets /= 2u;
    }
    if (spec->testsExits != 0u) tree->countdown = 1u + ((tree->runs * 2654435761u) >> (18u + tree->runs % 12u));
    return tree;
}

/* The closure that the property `atom` of an object with the prototype `proto` has, or 0. */
static uint32_t ch_tree_find_method(const ChVmState *vm, uint32_t proto, uint32_t atom) {
    const uint8_t *const cage = vm->cageBase;
    for (uint32_t depth = 0; proto != 0u && depth < 16u; depth++) {
        ChObjectCell cell;
        memcpy(&cell, cage + proto, sizeof(cell));
        if (cell.header.kind != CH_CELL_OBJECT || (cell.header.flags & CH_FLAG_ARGUMENTS) != 0u) return 0u;
        const ChShapeDesc *shape = ch_shape_desc(vm->shapeStore, cell.header.extra);
        if (shape == NULL || shape->special != 0u) return 0u;
        const uint32_t slot = ch_tree_slot(vm, shape, atom, 0u);
        if (slot != UINT32_MAX) {
            const uint32_t sv = ch_tree_slot_value(cage, proto, slot);
            return (sv & CH_STAG_MASK) == CH_STAG_CLOSURE ? sv & ~7u : 0u;
        }
        proto = cell.proto;
    }
    return 0u;
}

/* Checks an object that has not the header (or not the prototype) of the class in the tables. Returns 1 when the tree can
 * use the object as an object of the class: the slots of all properties are where the code expects them, and all methods
 * are the functions that the code has inside. The tables then know the object. */
CH_PRESERVE_MOST int chamois_tree_class(ChVmState *vm, struct ChTree *tree, const struct ChTreeSpec *spec, uint32_t classIdx, uint32_t sv) {
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == 0u) return 0;
    const uint8_t *const cage = vm->cageBase;
    const ChTreeClassSpec *const cs = &spec->classes[classIdx];
    ChTreeClass *const known = &tree->classes[classIdx];
    ChObjectCell cell;
    memcpy(&cell, cage + sv, sizeof(cell));
    const uint64_t header = ch_tree_header(cage, sv);
    const int hasProto = known->proto == cell.proto || cs->methodCount == 0u;
    if (hasProto && (known->header == header || known->header2 == header)) return 1;
    if (!hasProto && known->proto != CH_TREE_NO_PROTO) return 0;
    if (cell.header.kind != CH_CELL_OBJECT ||
        (cell.header.flags & (CH_FLAG_PROTO_HOLDER | CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS)) != 0u ||
        sv == vm->globalObj || sv == vm->globalLexEnv || sv == vm->objectProto || sv == vm->arrayProto) {
        return 0;
    }
    const ChShapeDesc *shape = ch_shape_desc(vm->shapeStore, cell.header.extra);
    if (shape == NULL || shape->special != 0u) return 0;
    const uint32_t fnId = tree->baseFn + spec->fnId;
    const uint32_t *words = cs->words;
    for (uint32_t i = 0; i < cs->propCount; i++, words += 2) {
        const uint32_t slot = words[1] & ~CH_TREE_PROP_WRITTEN;
        const uint32_t attrs = (words[1] & CH_TREE_PROP_WRITTEN) != 0u ? CH_PROP_WRITABLE : 0u;
        if (slot >= cell.header.aux || ch_tree_slot(vm, shape, ch_tree_atom(vm, fnId, words[0]), attrs) != slot ||
            ch_tree_slot_value(cage, sv, slot) == CH_SV_EMPTY) {
            return 0;
        }
    }
    uint32_t *const out = CH_TREE_WORDS(tree, spec->classCount);
    for (uint32_t i = 0; i < cs->methodCount; i++, words += 3) {
        const uint32_t atom = ch_tree_atom(vm, fnId, words[0]);
        if (atom == 0u || ch_shape_find(vm->shapeStore, shape, atom) != NULL) return 0;
        if (known->proto == cell.proto) continue;
        const uint32_t closure = ch_tree_find_method(vm, cell.proto, atom);
        if (closure == 0u) return 0;
        ChCellHeader ch;
        memcpy(&ch, cage + closure, sizeof(ch));
        if (ch.extra != tree->baseFn + words[1] || (ch.flags & CH_FLAG_CLASS_CTOR) != 0u || !ch_tree_function_is_ready(vm, ch.extra)) return 0;
        if ((ch.flags & CH_FLAG_OLD_GEN) == 0u) vm->hasNurseryMethodInPIC = 1u;
        out[words[2]] = closure;
    }
    if (cs->methodCount != 0u && known->proto != cell.proto) {
        // @ref LLP 0003#pic-invalidation-and-epochs -- a change of these prototypes must change the epoch
        vm->ops.holdPrototypes(vm, cell.proto);
        known->proto = cell.proto;
    }
    if (known->header == CH_TREE_NO_HEADER) {
        known->header = header;
    } else {
        known->header2 = header;
    }
    return 1;
}

/* A store to a hole of the array changes only its storage: no prototype has an element or a setter. */
CH_PRESERVE_MOST int chamois_tree_fills_hole(const ChVmState *vm, uint32_t arrayOff) {
    const uint8_t *const cage = vm->cageBase;
    ChArrayCell array;
    memcpy(&array, cage + arrayOff, sizeof(array));
    if (array.proto != vm->arrayProto || (array.header.flags & CH_FLAG_NON_EXTENSIBLE) != 0u || vm->objectProto == 0u) return 0;
    ChObjectCell ap, op;
    memcpy(&ap, cage + vm->arrayProto, sizeof(ap));
    memcpy(&op, cage + vm->objectProto, sizeof(op));
    return ap.header.extra == vm->safeArrayProtoShape && ap.proto == vm->objectProto &&
           op.header.extra == vm->safeObjectProtoShape && op.proto == 0u;
}

static uint64_t ch_tree_value(const ChVmState *vm, const ChTree *tree, const ChTreeSpec *spec, const uint32_t **state, const uint64_t *values) {
    const uint32_t entry = *(*state)++;
    const uint32_t i = entry >> 16;
    switch ((entry >> 8) & 0xffu) {
        case CH_TREE_VALUE_SV: return ch_unpack_sv(vm->cageBase, (uint32_t)values[i]);
        case CH_TREE_VALUE_INT: return ch_f64_to_u64_nonan((double)(int32_t)(uint32_t)values[i]);
        case CH_TREE_VALUE_F64: return ch_f64_to_u64(ch_u64_to_f64(values[i]));
        case CH_TREE_VALUE_BOOL: return values[i] != 0u ? CH_ETAG_TRUE : CH_ETAG_FALSE;
        case CH_TREE_VALUE_WORD: return CH_PTAG_CLOSURE | (uint64_t)CH_TREE_WORDS(tree, spec->classCount)[i];
        default: return ch_unpack_sv(vm->cageBase, *(*state)++);
    }
}

/* The interpreter has the code of the function, with caches. */
static inline int ch_tree_has_code(const ChVmState *vm, uint32_t fnId) {
    const ChFuncMeta *fm = &vm->funcs[fnId];
    return fm->code != chamois_interp_prep_stub_ptr() && (fm->pad0 & CH_FUNC_FLAG_COLD) == 0u;
}

/* Leaves the tree at exit number `exit`. The registers of the function with the loop (its frame is `fp`) get the values
 * that they have there. The interpreter runs the rest of the functions that the tree has active, and the result of the
 * first one goes into its register. `fp->regs` has the registers from the start of the loop before the call. */
// @ref LLP 0004#exits-of-call-trees -- the format of the states
int32_t chamois_tree_exit(ChVmState *vm, ChCallFrame *fp, struct ChTree *tree, uint32_t exit, const uint64_t *values) {
    const ChTreeSpec *const spec = tree->spec;
    const uint32_t *state = spec->states + spec->exits[exit];
    const uint32_t frameCount = *state++;
    uint32_t pcs[CH_TREE_MAX_FRAMES];
    ChCallFrame *frame = fp;
    for (uint32_t f = 0; f < frameCount; f++) {
        const uint32_t fnId = tree->baseFn + state[0], pc = state[1], call = state[2];
        state += 3;
        if (f != 0u) {
            ChCallFrame *below = frame++;
            frame->savedIp = NULL;
            frame->savedIcs = NULL;
            frame->regs = below->regs + vm->funcs[below->fnId].numRegs;
            frame->argPtr = frame->regs;
            frame->fnId = fnId;
            frame->thisVal = ch_tree_value(vm, tree, spec, &state, values);
            frame->closure = ch_as_ptr(ch_tree_value(vm, tree, spec, &state, values));
            frame->newTarget = CH_ETAG_UNDEFINED;
            frame->argc = (uint16_t)((call >> 8) & 0xffu);
            frame->dstReg = (uint8_t)call;
            frame->tryDepth = 0u;
            ch_fill_undefined_regs(frame->regs, vm->funcs[fnId].numRegs);
        }
        frame->pad = 0u;
        pcs[f] = pc;
        for (uint32_t n = call >> 16; n > 0u; n--) {
            const uint32_t reg = *state & 0xffu;
            frame->regs[reg] = ch_tree_value(vm, tree, spec, &state, values);
        }
    }
    if (frameCount == 1u) return CH_DISPATCH_OK;

    /* All values are in the frames now, where a GC finds them. */
    vm->fp = frame;
    int32_t st = CH_DISPATCH_OK;
    for (uint32_t f = 1; f < frameCount && st == CH_DISPATCH_OK; f++) {
        if (!ch_tree_has_code(vm, fp[f].fnId)) st = vm->ops.prepareFunc(vm, fp[f].fnId, 1u);
    }
    if (st == CH_DISPATCH_OK) {
        for (uint32_t f = 2; f < frameCount; f++) {
            const ChFuncMeta *below = &vm->funcs[fp[f - 1u].fnId];
            fp[f].savedIp = below->code + pcs[f - 1u];
            fp[f].savedIcs = below->ics;
        }
        uint64_t result = CH_ETAG_UNDEFINED;
        st = chamois_dispatch_resume(vm, fp + 1, frame, vm->funcs[frame->fnId].code + pcs[frameCount - 1u], &result);
        if (st == CH_DISPATCH_OK) fp->regs[fp[1].dstReg] = result;
    }
    vm->fp = fp;
    return st;
}
