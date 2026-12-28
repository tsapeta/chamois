/*
 * `str.split(regexp, limit)` and `str.match(regexp)` in C, for ASCII strings and RegExp objects that
 * have the built-in behavior. Included privately by Dispatch.c.
 *
 * Both functions first find all pieces of the subject, and then make the result array and its strings
 * with one nursery allocation. They return 0, with no change of any object, when the Swift version must
 * do the work: a changed RegExp.prototype, a pattern that needs ICU, a string that is not ASCII, or a
 * result that does not fit in the nursery.
 */

/* A part of the subject. `start` is UINT32_MAX for the value undefined (a capture group without a match). */
typedef struct {
    uint32_t start;
    uint32_t len;
} ChStrPiece;

typedef struct {
    ChStrPiece *items;
    uint32_t count;
    uint32_t cap;
    uint64_t stringBytes; /* the size of the string cells that the pieces need */
    ChStrPiece inlineItems[64];
} ChStrPieces;

static inline void ch_pieces_init(ChStrPieces *ps) {
    ps->items = ps->inlineItems;
    ps->count = 0u;
    ps->cap = 64u;
    ps->stringBytes = 0u;
}

static inline void ch_pieces_free(ChStrPieces *ps) {
    if (ps->items != ps->inlineItems) free(ps->items);
}

static CH_NOINLINE int ch_pieces_grow(ChStrPieces *ps) {
    if (ps->cap > (1u << 24)) return 0;
    const uint32_t cap = ps->cap * 4u;
    ChStrPiece *items = (ChStrPiece *)malloc((size_t)cap * sizeof(ChStrPiece));
    if (items == NULL) return 0;
    memcpy(items, ps->items, (size_t)ps->count * sizeof(ChStrPiece));
    ch_pieces_free(ps);
    ps->items = items;
    ps->cap = cap;
    return 1;
}

/* Whether a string with `len` bytes at `p` has a shared cell: the empty string and one character. */
static inline uint32_t ch_piece_shared_string(const ChVmState *vm, const uint8_t *p, uint32_t len) {
    if (len == 0u) return vm->regExpEmptyStrOff;
    if (len == 1u && vm->asciiCharStrings != NULL) return ch_as_ptr(vm->asciiCharStrings[*p & 0x7fu]);
    return 0u;
}

static inline int ch_pieces_add(ChStrPieces *ps, uint32_t start, uint32_t len) {
    if (__builtin_expect(ps->count == ps->cap, 0) && !ch_pieces_grow(ps)) return 0;
    ps->items[ps->count++] = (ChStrPiece){ start, len };
    if (start != UINT32_MAX) ps->stringBytes += ((uint64_t)sizeof(ChStringInlineCell) + len + 7u) & ~(uint64_t)7u;
    return 1;
}

/* An array of the strings of all pieces of `s`. Returns 0 when the nursery has no room for it. */
static int ch_pieces_to_array(ChVmState *vm, const ChStrPieces *ps, const uint8_t *s, uint64_t *out) {
    const uint32_t n = ps->count;
    const uint32_t cap = n < 4u ? 4u : n;
    const uint32_t stSz = (uint32_t)((sizeof(ChSmallValueArrayCell) + (size_t)cap * 4u + 7u) & ~(size_t)7u);
    const uint32_t arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~(size_t)7u);
    const uint32_t stOff = vm->nurseryPtr;
    const uint64_t end = (uint64_t)stOff + stSz + arrSz + ps->stringBytes;
    if (end > vm->nurseryEnd) return 0;
    uint8_t *cage = vm->cageBase;
    const uint32_t arrOff = stOff + stSz;
    const ChSmallValueArrayCell sa = { { CH_CELL_SV_ARRAY, 0u, 0, cap }, n, 0 };
    memcpy(cage + stOff, &sa, sizeof(sa));
    const ChArrayCell ac = { { CH_CELL_ARRAY, 0u, (uint16_t)CH_ELEM_PACKED_SV, n }, stOff, vm->arrayProto };
    memcpy(cage + arrOff, &ac, sizeof(ac));
    uint32_t cell = arrOff + arrSz;
    for (uint32_t i = 0u; i < n; i++) {
        const ChStrPiece piece = ps->items[i];
        uint32_t sv = CH_SV_UNDEFINED;
        if (piece.start != UINT32_MAX) {
            uint32_t strOff = ch_piece_shared_string(vm, s + piece.start, piece.len);
            if (strOff == 0u) {
                strOff = cell;
                const ChStringInlineCell hdr = { { CH_CELL_STRING_INLINE, CH_FLAG_ASCII, 0, piece.len }, 0, 0 };
                memcpy(cage + cell, &hdr, sizeof(hdr));
                ch_copy_small_bytes(cage + cell + sizeof(ChStringInlineCell), s + piece.start, piece.len);
                cell += (uint32_t)((sizeof(ChStringInlineCell) + (size_t)piece.len + 7u) & ~(size_t)7u);
            }
            sv = strOff | CH_STAG_STRING;
        }
        memcpy(cage + stOff + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, &sv, 4);
    }
    vm->nurseryPtr = cell;
    *out = CH_PTAG_OBJECT | (uint64_t)arrOff;
    return 1;
}

/* Reads the slot `slot` of the object `oc` at `off`, inline or in the overflow array. */
static inline int ch_object_slot_sv(const uint8_t *cage, uint32_t off, const ChObjectCell *oc, uint32_t slot, uint32_t *sv) {
    if (slot < oc->header.aux) {
        memcpy(sv, cage + off + sizeof(ChObjectCell) + (size_t)slot * 4u, 4);
        return 1;
    }
    if (oc->overflow == 0u) return 0;
    uint32_t len;
    memcpy(&len, cage + oc->overflow + offsetof(ChSmallValueArrayCell, len), 4);
    const uint32_t i = slot - oc->header.aux;
    if (i >= len) return 0;
    memcpy(sv, cage + oc->overflow + sizeof(ChSmallValueArrayCell) + (size_t)i * 4u, 4);
    return 1;
}

/* Whether the slot of RegExp.prototype still has its built-in function. `rp` has the pristine shape. */
static inline int ch_regexp_proto_method_is(const ChVmState *vm, const ChObjectCell *rp, uint32_t slot, uint32_t nativeId) {
    const uint8_t *cage = vm->cageBase;
    uint32_t sv;
    if (slot == UINT32_MAX || nativeId == UINT32_MAX || !ch_object_slot_sv(cage, vm->regexpProto, rp, slot, &sv)) return 0;
    if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == CH_STAG_OBJECT) return 0;
    ChCellHeader fh;
    memcpy(&fh, cage + (sv & ~7u), sizeof(fh));
    return fh.kind == CH_CELL_NATIVE_FN && (fh.flags & CH_FLAG_JSI_HOST_FN) == 0 && fh.extra == nativeId;
}

/* Finds the pieces of `s.split(re, lim)` (RegExp.prototype[Symbol.split]). Returns 0 on a bailout. */
static int ch_split_find_pieces(const ChRegex *re, const uint8_t *s, uint32_t sLen, uint32_t numRanges, uint32_t lim, ChStrPieces *ps) {
    int32_t caps[CH_RE_MAX_CAPTURES * 2];
    if (lim == 0u) return 1;
    if (sLen == 0u) {
        const int rc = ch_re_test_ascii(re, s, 0u, 0u, 1, NULL, NULL, 0);
        if (rc < 0) return 0;
        return rc != 0 || ch_pieces_add(ps, 0u, 0u);
    }
    uint32_t p = 0u, q = 0u;
    while (q < sLen) {
        for (uint32_t k = 2u; k < numRanges * 2u; k++) caps[k] = -1;
        const int rc = ch_re_exec_ascii(re, s, (size_t)sLen, (size_t)q, 0, caps, (int32_t)(numRanges * 2u), 0);
        if (rc < 0) return 0;
        if (rc == 0) break;
        const uint32_t m0 = (uint32_t)caps[0];
        const uint32_t m1 = (uint32_t)caps[1];
        if (m0 >= sLen) break;
        if (m1 == p) {
            q = m0 + 1u;
            continue;
        }
        if (!ch_pieces_add(ps, p, m0 - p)) return 0;
        if (ps->count == lim) return 1;
        p = m1;
        for (uint32_t k = 1u; k < numRanges; k++) {
            const int32_t cs = caps[k * 2u], ce = caps[k * 2u + 1u];
            const int matched = cs >= 0 && ce >= cs;
            if (!ch_pieces_add(ps, matched ? (uint32_t)cs : UINT32_MAX, matched ? (uint32_t)(ce - cs) : 0u)) return 0;
            if (ps->count == lim) return 1;
        }
        q = p;
    }
    return ch_pieces_add(ps, p, sLen - p);
}

static __attribute__((noinline)) int ch_interp_str_split_regexp(
    ChVmState *vm, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out
) {
    if (vm->gcStress != 0 || vm->hasFuelLimit != 0 || vm->arrayProto == 0 || argc < 1u ||
        !ch_is_string(thisVal) || !ch_is_object(args[0])) {
        return 0;
    }
    uint32_t lim = UINT32_MAX;
    if (argc >= 2u && args[1] != CH_ETAG_UNDEFINED) {
        if (!ch_is_number(args[1])) return 0;
        lim = ch_f64_to_u32(ch_u64_to_f64(args[1]));
    }
    const uint8_t *cage = vm->cageBase;
    if (vm->regExpFastCache == NULL || vm->regExpCacheEpoch != vm->majorGCs ||
        vm->regExpProtoMutated != 0 || vm->regExpProtoPristineShape == 0 ||
        vm->regexpProto == 0 || vm->regExpShapeId == 0 ||
        vm->regExpProtoCtorSlot == UINT32_MAX || vm->regExpCtor == 0u ||
        vm->regExpCtorPristineShape == 0u || vm->regExpCtorSpeciesSlot == UINT32_MAX ||
        vm->regExpCtorSpeciesGetterId == CH_NO_ACCESSOR_FN) {
        return 0;
    }
    const uint8_t *s = NULL;
    uint32_t sLen = 0u;
    if (!ch_interp_ascii_bytes(cage, thisVal, &s, &sLen) || sLen > (1u << 24)) return 0;
    const uint32_t rxOff = ch_as_ptr(args[0]);
    if (rxOff == 0u) return 0;
    ChObjectCell oc;
    memcpy(&oc, cage + rxOff, sizeof(oc));
    if (oc.header.kind != CH_CELL_OBJECT || oc.header.extra != vm->regExpShapeId ||
        oc.proto != vm->regexpProto || oc.header.aux < 4u) {
        return 0;
    }
    /* Verify RegExp.prototype.{exec, [Symbol.split], constructor} and RegExp[Symbol.species]. */
    ChObjectCell rpObj;
    memcpy(&rpObj, cage + vm->regexpProto, sizeof(rpObj));
    if (rpObj.header.extra != vm->regExpProtoPristineShape ||
        !ch_regexp_proto_method_is(vm, &rpObj, vm->regExpProtoExecSlot, vm->defaultRegExpExecNativeId) ||
        !ch_regexp_proto_method_is(vm, &rpObj, vm->regExpProtoSplitSlot, vm->defaultRegExpSplitNativeId)) {
        return 0;
    }
    {
        uint32_t sv;
        if (!ch_object_slot_sv(cage, vm->regexpProto, &rpObj, vm->regExpProtoCtorSlot, &sv)) return 0;
        if (ch_unpack_sv(cage, sv) != vm->regExpCtor) return 0;
        const uint32_t ctorOff = ch_as_ptr(vm->regExpCtor);
        if (ctorOff == 0u) return 0;
        ChNativeFnCell nf;
        memcpy(&nf, cage + ctorOff, sizeof(nf));
        if (nf.hostId == 0u) return 0;
        ChObjectCell cpObj;
        memcpy(&cpObj, cage + nf.hostId, sizeof(cpObj));
        if (cpObj.header.kind != CH_CELL_OBJECT || cpObj.header.extra != vm->regExpCtorPristineShape) return 0;
        if (!ch_object_slot_sv(cage, nf.hostId, &cpObj, vm->regExpCtorSpeciesSlot, &sv)) return 0;
        if ((sv & CH_STAG_MASK) != CH_STAG_OBJECT || sv == CH_STAG_OBJECT) return 0;
        ChAccessorCell acc;
        memcpy(&acc, cage + (sv & ~7u), sizeof(acc));
        if (acc.header.kind != CH_CELL_ACCESSOR || (acc.header.aux & CH_ACC_AUX_JS_GETTER) != 0 ||
            acc.getterFnId != vm->regExpCtorSpeciesGetterId) {
            return 0;
        }
    }
    uint32_t rxSlots[4];
    memcpy(rxSlots, cage + rxOff + sizeof(ChObjectCell), sizeof(rxSlots));
    if ((rxSlots[0] & CH_STAG_MASK) != CH_STAG_STRING) return 0;
    const uint32_t patOff = rxSlots[0] & ~7u;
    const uint32_t flgOff = ((rxSlots[1] & CH_STAG_MASK) == CH_STAG_STRING) ? (rxSlots[1] & ~7u) : 0u;
    const ChRegExpFastEntry *reEntry = ch_regexp_fast_lookup_rx(vm, rxOff, rxSlots, patOff, flgOff);
    if (reEntry == NULL || reEntry->nativeRegex == NULL ||
        reEntry->numRanges == 0u || reEntry->numRanges > CH_RE_MAX_CAPTURES) {
        return 0;
    }
    ChStrPieces ps;
    ch_pieces_init(&ps);
    const int ok = ch_split_find_pieces((const ChRegex *)reEntry->nativeRegex, s, sLen, reEntry->numRanges, lim, &ps) &&
        ch_pieces_to_array(vm, &ps, s, out);
    ch_pieces_free(&ps);
    return ok;
}

/* `str.match(regexp)`: RegExp.prototype[Symbol.match] for a RegExp without changes. */
static __attribute__((noinline)) int ch_interp_str_match_regexp(
    ChVmState *vm, uint64_t thisVal, uint64_t rxArg, uint64_t *out
) {
    if (vm->gcStress != 0 || vm->hasFuelLimit != 0 || vm->arrayProto == 0 || !ch_is_string(thisVal) || !ch_is_object(rxArg)) return 0;
    ChReplaceSubject q;
    if (!ch_replace_prepare(vm, thisVal, rxArg, &q)) return 0;
    ChObjectCell rp;
    memcpy(&rp, vm->cageBase + vm->regexpProto, sizeof(rp));
    if (!ch_regexp_proto_method_is(vm, &rp, vm->regExpProtoMatchSlot, vm->defaultRegExpMatchNativeId)) return 0;
    if (!q.isGlobal) return ch_interp_regexp_test_exec_ex(vm, 1, 0, rxArg, &thisVal, 1u, out);
    if (!q.sIsAscii || q.sLen > (1u << 24)) return 0;
    ChStrPieces ps;
    ch_pieces_init(&ps);
    int ok = 1;
    for (uint32_t pos = 0u; pos <= q.sLen;) {
        int32_t caps[2];
        const int rc = ch_re_exec_ascii(q.re, q.s, (size_t)q.sLen, (size_t)pos, q.isSticky, caps, 2, 0);
        if (rc == 0) break;
        const uint32_t m0 = (uint32_t)caps[0], m1 = (uint32_t)caps[1];
        if (rc < 0 || !ch_pieces_add(&ps, m0, m1 - m0)) {
            ok = 0;
            break;
        }
        pos = m1 == m0 ? m1 + 1u : m1;
    }
    if (ok) {
        if (ps.count == 0u) {
            *out = CH_ETAG_NULL;
        } else {
            ok = ch_pieces_to_array(vm, &ps, q.s, out);
        }
        if (ok) ch_regexp_reset_last_index(vm, q.rxOff);
    }
    ch_pieces_free(&ps);
    return ok;
}

/* The primary weight of each printable ASCII character in the root collation order of CLDR, and 0 for
 * the control characters. The two cases of a letter have the same weight. It must be equal to
 * IntlFormatterEngine.asciiWeights. */
static const uint8_t ch_ascii_collation_weights[128] = {
    [' '] = 1, ['_'] = 2, ['-'] = 3, [','] = 4, [';'] = 5, [':'] = 6, ['!'] = 7, ['?'] = 8, ['.'] = 9,
    ['\''] = 10, ['"'] = 11, ['('] = 12, [')'] = 13, ['['] = 14, [']'] = 15, ['{'] = 16, ['}'] = 17,
    ['@'] = 18, ['*'] = 19, ['/'] = 20, ['\\'] = 21, ['&'] = 22, ['#'] = 23, ['%'] = 24, ['`'] = 25,
    ['^'] = 26, ['+'] = 27, ['<'] = 28, ['='] = 29, ['>'] = 30, ['|'] = 31, ['~'] = 32, ['$'] = 33,
    ['0'] = 34, ['1'] = 35, ['2'] = 36, ['3'] = 37, ['4'] = 38, ['5'] = 39, ['6'] = 40, ['7'] = 41, ['8'] = 42, ['9'] = 43,
    ['A'] = 100, ['B'] = 101, ['C'] = 102, ['D'] = 103, ['E'] = 104, ['F'] = 105, ['G'] = 106, ['H'] = 107, ['I'] = 108,
    ['J'] = 109, ['K'] = 110, ['L'] = 111, ['M'] = 112, ['N'] = 113, ['O'] = 114, ['P'] = 115, ['Q'] = 116, ['R'] = 117,
    ['S'] = 118, ['T'] = 119, ['U'] = 120, ['V'] = 121, ['W'] = 122, ['X'] = 123, ['Y'] = 124, ['Z'] = 125,
    ['a'] = 100, ['b'] = 101, ['c'] = 102, ['d'] = 103, ['e'] = 104, ['f'] = 105, ['g'] = 106, ['h'] = 107, ['i'] = 108,
    ['j'] = 109, ['k'] = 110, ['l'] = 111, ['m'] = 112, ['n'] = 113, ['o'] = 114, ['p'] = 115, ['q'] = 116, ['r'] = 117,
    ['s'] = 118, ['t'] = 119, ['u'] = 120, ['v'] = 121, ['w'] = 122, ['x'] = 123, ['y'] = 124, ['z'] = 125,
};

/* `a.localeCompare(b)` without other arguments, for ASCII strings and a default locale that has the root
 * order (ChVmState.localeCompareIsAscii). The same as IntlFormatterEngine.compareASCII. */
static __attribute__((noinline)) int ch_interp_str_locale_compare(
    const ChVmState *vm, uint64_t aVal, uint64_t bVal, uint64_t *out
) {
    const uint8_t *a, *b;
    uint32_t aLen, bLen;
    if (vm->localeCompareIsAscii == 0u || !ch_is_string(aVal) || !ch_is_string(bVal) ||
        !ch_interp_ascii_bytes(vm->cageBase, aVal, &a, &aLen) || !ch_interp_ascii_bytes(vm->cageBase, bVal, &b, &bLen)) {
        return 0;
    }
    const uint32_t n = aLen < bLen ? aLen : bLen;
    int32_t order = 0;
    for (uint32_t i = 0u; i < n; i++) {
        const uint8_t x = ch_ascii_collation_weights[a[i] & 0x7fu], y = ch_ascii_collation_weights[b[i] & 0x7fu];
        if (x == 0u || y == 0u) return 0;
        if (x != y) {
            /* A control character after this one has no weight of its own: Swift decides. */
            if ((i + 1u < aLen && ch_ascii_collation_weights[a[i + 1u] & 0x7fu] == 0u) ||
                (i + 1u < bLen && ch_ascii_collation_weights[b[i + 1u] & 0x7fu] == 0u)) {
                return 0;
            }
            *out = ch_f64_to_u64(x < y ? -1.0 : 1.0);
            return 1;
        }
        /* The first difference in case decides, and lower case comes first. */
        if (order == 0 && a[i] != b[i]) order = a[i] > b[i] ? -1 : 1;
    }
    if (aLen != bLen) {
        if (ch_ascii_collation_weights[(aLen > n ? a[n] : b[n]) & 0x7fu] == 0u) return 0;
        order = aLen < bLen ? -1 : 1;
    }
    *out = ch_f64_to_u64((double)order);
    return 1;
}
