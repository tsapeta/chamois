/* Array.prototype.sort and toSorted in C, and the order of strings.
 * @ref LLP 0003#sort-in-c -- three kinds of sort, and which cases Swift runs
 *
 * Dispatch.c includes this file. ArraySort.swift has the same algorithm for the cases that need
 * Swift: sparse arrays, holes, array-likes, comparators that are not plain closures, the default
 * order of values that are not strings, and runs with a fuel limit. */

/* ---- The order of strings ---- */

/* Code unit `*unit` of the WTF-8 bytes s[0 ..< len] at byte *i, with *low for the second unit of a
 * surrogate pair (or -1). Returns 0 at the end. The caller starts at the first byte of a code point. */
static int ch_wtf8_next_unit(const uint8_t *s, size_t len, size_t *i, int32_t *low, int32_t *unit) {
    if (*low >= 0) {
        *unit = *low;
        *low = -1;
        return 1;
    }
    if (*i >= len) return 0;
    const size_t left = len - *i;
    const uint8_t *p = s + *i;
    const uint8_t b0 = p[0];
    if (b0 < 0x80u) {
        *unit = b0;
        *i += 1u;
    } else if ((b0 & 0xE0u) == 0xC0u && left > 1u) {
        *unit = ((b0 & 0x1F) << 6) | (p[1] & 0x3F);
        *i += 2u;
    } else if ((b0 & 0xF0u) == 0xE0u && left > 2u) {
        *unit = ((b0 & 0x0F) << 12) | ((p[1] & 0x3F) << 6) | (p[2] & 0x3F);
        *i += 3u;
    } else if ((b0 & 0xF8u) == 0xF0u && left > 3u) {
        const int32_t cp = ((b0 & 0x07) << 18) | ((p[1] & 0x3F) << 12) | ((p[2] & 0x3F) << 6) | (p[3] & 0x3F);
        *i += 4u;
        if (cp >= 0x10000 && cp <= 0x10FFFF) {
            *unit = 0xD800 + ((cp - 0x10000) >> 10);
            *low = 0xDC00 + ((cp - 0x10000) & 0x3FF);
        } else {
            *unit = 0xFFFD;
        }
    } else {
        *unit = 0xFFFD;
        *i += 1u;
    }
    return 1;
}

/* Compares two strings in WTF-8 by their UTF-16 code units, as IsLessThan and SortCompare do.
 * Returns -1, 0, or 1.
 *
 * The order of the bytes is the order of the code points. It is also the order of the code units,
 * except when a code point above U+FFFF (a surrogate pair, lead byte 0xF0 or above) meets a code
 * unit from 0xD000 through 0xFFFF (lead byte 0xED or above). Only then this function decodes. */
int32_t chamois_wtf8_compare(const uint8_t *a, size_t aLen, const uint8_t *b, size_t bLen) {
    const size_t n = aLen < bLen ? aLen : bLen;
    size_t i = 0u;
    while (i + 8u <= n) {
        uint64_t x, y;
        memcpy(&x, a + i, 8);
        memcpy(&y, b + i, 8);
        if (x != y) {
            /* All supported platforms are little-endian: the lowest set bit is in the first byte
             * that differs. */
            i += (size_t)(__builtin_ctzll(x ^ y) >> 3);
            break;
        }
        i += 8u;
    }
    while (i < n && a[i] == b[i]) i++;
    if (i == n) return aLen == bLen ? 0 : (aLen < bLen ? -1 : 1);
    const uint8_t x = a[i], y = b[i];
    if (__builtin_expect(x < 0xEDu || y < 0xEDu, 1)) return x < y ? -1 : 1;
    /* Two lead bytes. The bytes before `i` are equal, so the two code points start here. */
    size_t ia = i, ib = i;
    int32_t lowA = -1, lowB = -1;
    for (;;) {
        int32_t ua = -1, ub = -1;
        const int moreA = ch_wtf8_next_unit(a, aLen, &ia, &lowA, &ua);
        const int moreB = ch_wtf8_next_unit(b, bLen, &ib, &lowB, &ub);
        if (ua != ub) return ua < ub ? -1 : 1;
        if (!moreA || !moreB) return 0;
    }
}

/* Compares two string values. Returns 0 when one of them is not a string, else 1 with -1, 0, or 1 in
 * *order. Runs no script code and does not allocate. */
int32_t chamois_string_compare(const ChVmState *vm, uint64_t lhs, uint64_t rhs, int32_t *order) {
    const uint8_t *a, *b;
    uint32_t aLen, bLen;
    uint8_t flags;
    if (!ch_interp_str_bytes(vm->cageBase, lhs, &a, &aLen, &flags) ||
        !ch_interp_str_bytes(vm->cageBase, rhs, &b, &bLen, &flags)) {
        return 0;
    }
    *order = chamois_wtf8_compare(a, aLen, b, bLen);
    return 1;
}

/* ---- The sort ---- */

/* One element: its index in the value buffer, and what the comparison reads. */
typedef struct {
    union {
        double num;           /* CH_SORT_NUMBERS */
        const uint8_t *bytes; /* CH_SORT_STRINGS */
    } key;
    uint32_t len;             /* CH_SORT_STRINGS: the number of bytes */
    uint32_t idx;
} ChSortItem;

enum {
    CH_SORT_CALLS,   /* each comparison evaluates the comparator */
    CH_SORT_NUMBERS, /* the comparator is a difference of two numbers, which are in the items */
    CH_SORT_STRINGS, /* the default order of strings */
};

typedef struct {
    ChVmState *vm;
    const uint64_t *comparator; /* rooted slots: a GC during a comparison updates the values */
    const uint64_t *vals;
    uint32_t fnId;
    int32_t status;
    int ranCode;                /* a comparison ran the interpreter or Swift */
    uint32_t misses;            /* see ch_interp_eval_callback */
} ChSortCalls;

/* comparefn(vals[x], vals[y]) > 0, or -1 with calls->status set when the call or ToNumber fails. */
static __attribute__((noinline)) int ch_sort_call(ChSortCalls *calls, uint32_t x, uint32_t y) {
    ChVmState *vm = calls->vm;
    const uint64_t args[2] = { calls->vals[x], calls->vals[y] };
    uint64_t ret;
    if (!ch_interp_eval_callback(vm, ch_as_ptr(*calls->comparator), calls->fnId, &calls->misses, CH_ETAG_UNDEFINED, args, 2u, &ret)) {
        calls->ranCode = 1;
        const int32_t st = ch_interp_call_closure_nested(vm, ch_as_ptr(*calls->comparator), calls->fnId, CH_ETAG_UNDEFINED, args, 2u, &ret);
        if (__builtin_expect(st != CH_DISPATCH_OK, 0)) {
            calls->status = st;
            return -1;
        }
    }
    if (__builtin_expect(ch_is_number(ret), 1)) return ch_u64_to_f64(ret) > 0.0;
    if (ret == CH_ETAG_TRUE) return 1;
    if (ret == CH_ETAG_FALSE || ret == CH_ETAG_UNDEFINED || ret == CH_ETAG_NULL) return 0;
    double num = 0.0;
    calls->ranCode = 1;
    const int32_t st = vm->ops.toNumber(vm, ret, &num);
    if (st != CH_DISPATCH_OK) {
        calls->status = st;
        return -1;
    }
    return num > 0.0;
}

/* 1 when `y` must come before `x`, where x is before y in the current order; -1 on an error. */
static inline __attribute__((always_inline)) int ch_sort_greater(ChSortCalls *calls, int mode, const ChSortItem *x, const ChSortItem *y) {
    if (mode == CH_SORT_NUMBERS) return x->key.num - y->key.num > 0.0;
    if (mode == CH_SORT_STRINGS) return chamois_wtf8_compare(x->key.bytes, x->len, y->key.bytes, y->len) > 0;
    return ch_sort_call(calls, x->idx, y->idx);
}

/* The length that the insertion sort gives to a shorter run: `n` when it is below 64, else a value
 * from 32 through 64 that makes n / minRun a power of 2 or a little less. */
static inline uint32_t ch_sort_min_run(uint32_t n) {
    uint32_t r = 0u;
    while (n >= 64u) {
        r |= n & 1u;
        n >>= 1;
    }
    return n + r;
}

/* Merges a[lo ..< mid] and a[mid ..< hi], which are in order. It first drops the start of the left
 * run and the end of the right run that are in place, then copies the shorter rest to `tmp`. */
static inline __attribute__((always_inline)) int ch_sort_merge(ChSortCalls *calls, int mode, ChSortItem *a, uint32_t lo, uint32_t mid, uint32_t hi, ChSortItem *tmp) {
    int g = ch_sort_greater(calls, mode, &a[mid - 1u], &a[mid]);
    if (g <= 0) return g;
    /* The first element of the left run that is greater than a[mid]. a[mid - 1] is one. */
    uint32_t l = lo, r = mid - 1u;
    while (l < r) {
        const uint32_t m = (l + r) >> 1;
        g = ch_sort_greater(calls, mode, &a[m], &a[mid]);
        if (g < 0) return -1;
        if (g) r = m; else l = m + 1u;
    }
    lo = l;
    /* The first element of the right run that is not less than a[mid - 1]. a[mid] is less. */
    l = mid + 1u;
    r = hi;
    while (l < r) {
        const uint32_t m = (l + r) >> 1;
        g = ch_sort_greater(calls, mode, &a[mid - 1u], &a[m]);
        if (g < 0) return -1;
        if (g) l = m + 1u; else r = m;
    }
    hi = l;
    const uint32_t n1 = mid - lo, n2 = hi - mid;
    if (n1 <= n2) {
        memcpy(tmp, a + lo, (size_t)n1 * sizeof(*a));
        uint32_t i = 0u, j = mid, k = lo;
        while (i < n1 && j < hi) {
            g = ch_sort_greater(calls, mode, &tmp[i], &a[j]);
            if (g < 0) return -1;
            a[k++] = g ? a[j++] : tmp[i++];
        }
        memcpy(a + k, tmp + i, (size_t)(n1 - i) * sizeof(*a));
    } else {
        memcpy(tmp, a + mid, (size_t)n2 * sizeof(*a));
        uint32_t i = mid, j = n2, k = hi; /* each is one above the next element */
        while (i > lo && j > 0u) {
            g = ch_sort_greater(calls, mode, &a[i - 1u], &tmp[j - 1u]);
            if (g < 0) return -1;
            a[--k] = g ? a[--i] : tmp[--j];
        }
        memcpy(a + lo, tmp, (size_t)j * sizeof(*a));
    }
    return 0;
}

/* A stable merge sort that does less work for input that has ordered parts: it finds the runs that
 * are in order, makes short runs longer with a binary insertion sort, and then merges adjacent runs.
 * `tmp` has room for n / 2 items, and `runs` for n / 32 + 2 numbers. Returns -1 on an error. A
 * comparator that is not a consistent order gives an order that is not defined, but `a` always is a
 * permutation of the input. */
static inline __attribute__((always_inline)) int ch_sort_items(ChSortCalls *calls, int mode, ChSortItem *a, uint32_t n, ChSortItem *tmp, uint32_t *runs) {
    const uint32_t minRun = ch_sort_min_run(n);
    uint32_t numRuns = 0u; /* runs[k] is the end of run k */
    int g;
    for (uint32_t lo = 0u; lo < n; ) {
        /* The run at `lo`: elements that do not decrease, or elements that strictly decrease. The
         * second kind is reversed, which keeps the sort stable since it has no equal elements. */
        uint32_t hi = lo + 1u;
        if (hi < n) {
            const int down = ch_sort_greater(calls, mode, &a[lo], &a[hi]);
            if (down < 0) return -1;
            for (hi++; hi < n; hi++) {
                g = ch_sort_greater(calls, mode, &a[hi - 1u], &a[hi]);
                if (g < 0) return -1;
                if (g != down) break;
            }
            if (down) {
                for (uint32_t i = lo, j = hi - 1u; i < j; i++, j--) {
                    const ChSortItem t = a[i];
                    a[i] = a[j];
                    a[j] = t;
                }
            }
        }
        const uint32_t want = n - lo < minRun ? n : lo + minRun;
        for (; hi < want; hi++) {
            const ChSortItem pivot = a[hi];
            uint32_t l = lo, r = hi;
            while (l < r) {
                const uint32_t m = (l + r) >> 1;
                g = ch_sort_greater(calls, mode, &a[m], &pivot);
                if (g < 0) return -1;
                if (g) r = m; else l = m + 1u;
            }
            memmove(&a[l + 1u], &a[l], (size_t)(hi - l) * sizeof(*a));
            a[l] = pivot;
        }
        runs[numRuns++] = hi;
        lo = hi;
    }
    while (numRuns > 1u) {
        uint32_t lo = 0u, out = 0u, k = 0u;
        for (; k + 1u < numRuns; k += 2u) {
            if (ch_sort_merge(calls, mode, a, lo, runs[k], runs[k + 1u], tmp) < 0) return -1;
            lo = runs[k + 1u];
            runs[out++] = lo;
        }
        if (k < numRuns) runs[out++] = runs[k];
        numRuns = out;
    }
    return 0;
}

static __attribute__((noinline)) int ch_sort_items_calls(ChSortCalls *calls, ChSortItem *a, uint32_t n, ChSortItem *tmp, uint32_t *runs) {
    return ch_sort_items(calls, CH_SORT_CALLS, a, n, tmp, runs);
}
static __attribute__((noinline)) void ch_sort_items_numbers(ChSortItem *a, uint32_t n, ChSortItem *tmp, uint32_t *runs) {
    (void)ch_sort_items(NULL, CH_SORT_NUMBERS, a, n, tmp, runs);
}
static __attribute__((noinline)) void ch_sort_items_strings(ChSortItem *a, uint32_t n, ChSortItem *tmp, uint32_t *runs) {
    (void)ch_sort_items(NULL, CH_SORT_STRINGS, a, n, tmp, runs);
}

/* Reads the numbers that a comparator of the form `(a, b) => a - b`, `(a, b) => a.p - b.p`, or the
 * same with a and b exchanged compares, into items[0 ..< n]. For the exchanged form the keys are
 * negated: (-x) - (-y) is y - x for all numbers. Returns 0 when the comparator has a different form,
 * when a value is not a number, or when `p` is not in the property cache for one of the objects. */
static int ch_sort_number_keys(const ChVmState *vm, const ChFuncMeta *cfm, const uint64_t *vals, uint32_t n, ChSortItem *items) {
    if (cfm->leafKind != CH_LEAF_PURE || cfm->numParams < 2u) return 0;
    const uint32_t *code = cfm->code;
    const ChPic4 *ic = NULL, *ic2 = NULL;
    int swapped;
    const uint32_t op0 = ch_pure_op[OP_OF(code[0])];
    if (op0 == CH_OP_SUB && OP_OF(code[1]) == CH_OP_RET) {
        const uint32_t b = B_OF(code[0]), c = C_OF(code[0]);
        if (b + c != 1u || A_OF(code[0]) != A_OF(code[1])) return 0;
        swapped = b == 1u;
    } else if (op0 == CH_OP_GET_PROP && ch_pure_op[OP_OF(code[2])] == CH_OP_GET_PROP &&
               ch_pure_op[OP_OF(code[4])] == CH_OP_SUB && OP_OF(code[5]) == CH_OP_RET) {
        const uint32_t x = A_OF(code[0]), y = A_OF(code[2]), p = B_OF(code[0]), q = B_OF(code[2]);
        if (p + q != 1u || x == q || x == y || (code[1] & 0xffffu) != (code[3] & 0xffffu) ||
            A_OF(code[4]) != A_OF(code[5])) {
            return 0;
        }
        const uint32_t b = B_OF(code[4]), c = C_OF(code[4]);
        if (b == x && c == y) swapped = p == 1u;
        else if (b == y && c == x) swapped = q == 1u;
        else return 0;
        ic = &cfm->ics[code[1] >> 16];
        ic2 = &cfm->ics[code[3] >> 16];
    } else {
        return 0;
    }
    const uint8_t *cage = vm->cageBase;
    for (uint32_t i = 0u; i < n; i++) {
        uint64_t v = vals[i];
        if (ic != NULL) {
            const uint64_t obj = v;
            if (!ch_pic_get_prop_own4(cage, obj, ic, &v) && !ch_pic_get_prop_own4(cage, obj, ic2, &v)) return 0;
        }
        if (!ch_is_number(v)) return 0;
        const double d = ch_u64_to_f64(v);
        items[i].key.num = swapped ? -d : d;
        items[i].idx = i;
    }
    return 1;
}

/* Stores the sorted elements of the array at `off` when nothing ran since the sort read them: the
 * array and its storage are the same, and each element is still in its old place. */
static void ch_sort_store_in_place(ChVmState *vm, uint32_t off, const ChSortItem *items, uint32_t n, void *buf) {
    uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    if (ac.header.aux == CH_ELEM_PACKED_DOUBLE) {
        uint8_t *el = cage + ac.storage + sizeof(ChDoubleArrayCell);
        double *out = (double *)buf;
        for (uint32_t i = 0u; i < n; i++) memcpy(&out[i], el + (size_t)items[i].idx * 8u, 8);
        memcpy(el, out, (size_t)n * 8u);
        return;
    }
    uint8_t *el = cage + ac.storage + sizeof(ChSmallValueArrayCell);
    uint32_t *out = (uint32_t *)buf;
    for (uint32_t i = 0u; i < n; i++) memcpy(&out[i], el + (size_t)items[i].idx * 4u, 4);
    memcpy(el, out, (size_t)n * 4u);
    /* An incremental mark can be between two parts of this storage. */
    for (uint32_t i = 0u; i < n; i++) ch_check_write_barrier(vm, ac.storage, out[i]);
}

/* Detects a pure `(a, b) => a - b` (outDesc = 0) or `(a, b) => b - a` (outDesc = 1) comparator. */
static inline int ch_sort_is_direct_num_sub(const ChFuncMeta *cfm, int *outDesc) {
    if (cfm->leafKind != CH_LEAF_PURE || cfm->numParams < 2u || cfm->codeLen < 2u) return 0;
    const uint32_t *code = cfm->code;
    if (ch_pure_op[OP_OF(code[0])] != CH_OP_SUB || OP_OF(code[1]) != CH_OP_RET) return 0;
    const uint32_t b = B_OF(code[0]), c = C_OF(code[0]);
    if (b + c != 1u || A_OF(code[0]) != A_OF(code[1])) return 0;
    *outDesc = (b == 1u);
    return 1;
}

/* Stable O(n) LSD radix sort in place for a dense all-SMI PACKED_SV array (n >= 128).
 * Returns 1 if sorted in place, 0 if any element is not an SMI (or OOM) so caller falls back. */
static __attribute__((noinline)) int ch_sort_radix_smi_in_place(uint8_t *el, uint32_t n, int desc) {
    uint32_t hist[4][256];
    memset(hist, 0, sizeof(hist));
    const uint32_t xorMask = desc ? 0x7FFFFFFFu : 0x80000000u;

    /* Single pass: verify every element is an SMI (also rules out holes, undefined, and pointers)
     * and populate all 4 byte histograms. */
    for (uint32_t i = 0u; i < n; i++) {
        uint32_t sv;
        memcpy(&sv, el + (size_t)i * 4u, 4u);
        if (__builtin_expect((sv & CH_STAG_MASK) != CH_STAG_SMI, 0)) return 0;
        const uint32_t key = sv ^ xorMask;
        hist[0][key & 0xFFu]++;
        hist[1][(key >> 8) & 0xFFu]++;
        hist[2][(key >> 16) & 0xFFu]++;
        hist[3][key >> 24]++;
    }

    uint32_t *mem = (uint32_t *)malloc((size_t)n * 2u * sizeof(uint32_t));
    if (mem == NULL) return 0;
    uint32_t *buf = mem;
    uint32_t *tmp = mem + n;

    for (uint32_t i = 0u; i < n; i++) {
        uint32_t sv;
        memcpy(&sv, el + (size_t)i * 4u, 4u);
        buf[i] = sv ^ xorMask;
    }

    uint32_t *src = buf;
    uint32_t *dst = tmp;
    for (uint32_t pass = 0u; pass < 4u; pass++) {
        uint32_t *h = hist[pass];
        const uint32_t shift = pass * 8u;
        const uint32_t b0 = (src[0] >> shift) & 0xFFu;
        if (h[b0] == n) continue;
        uint32_t sum = 0u;
        for (uint32_t j = 0u; j < 256u; j++) {
            uint32_t c = h[j];
            h[j] = sum;
            sum += c;
        }
        for (uint32_t i = 0u; i < n; i++) {
            const uint32_t v = src[i];
            dst[h[(v >> shift) & 0xFFu]++] = v;
        }
        uint32_t *sw = src; src = dst; dst = sw;
    }

    for (uint32_t i = 0u; i < n; i++) {
        const uint32_t sv = src[i] ^ xorMask;
        memcpy(el + (size_t)i * 4u, &sv, 4u);
    }
    free(mem);
    return 1;
}

/* Stable O(n) LSD radix sort in place for a dense PACKED_DOUBLE array (n >= 128) with no NaN or -0.0.
 * Returns 1 if sorted in place, 0 if any element is NaN or -0.0 (or OOM) so caller falls back. */
static __attribute__((noinline)) int ch_sort_radix_double_in_place(uint8_t *el, uint32_t n, int desc) {
    uint32_t hist[8][256];
    memset(hist, 0, sizeof(hist));
    const uint64_t flipDesc = desc ? ~UINT64_C(0) : UINT64_C(0);

    for (uint32_t i = 0u; i < n; i++) {
        uint64_t u;
        memcpy(&u, el + (size_t)i * 8u, 8u);
        /* Reject NaN and -0.0 (TimSort preserves exact -0.0 vs +0.0 stability and NaN order). */
        if (__builtin_expect(((u & UINT64_C(0x7FF0000000000000)) == UINT64_C(0x7FF0000000000000) &&
                              (u & UINT64_C(0x000FFFFFFFFFFFFF)) != 0ULL) ||
                             u == UINT64_C(0x8000000000000000), 0)) {
            return 0;
        }
        const uint64_t mask = (uint64_t)(-(int64_t)(u >> 63)) | UINT64_C(0x8000000000000000);
        const uint64_t key = (u ^ mask) ^ flipDesc;
        hist[0][key & 0xFFu]++;
        hist[1][(key >> 8) & 0xFFu]++;
        hist[2][(key >> 16) & 0xFFu]++;
        hist[3][(key >> 24) & 0xFFu]++;
        hist[4][(key >> 32) & 0xFFu]++;
        hist[5][(key >> 40) & 0xFFu]++;
        hist[6][(key >> 48) & 0xFFu]++;
        hist[7][key >> 56]++;
    }

    uint64_t *mem = (uint64_t *)malloc((size_t)n * 2u * sizeof(uint64_t));
    if (mem == NULL) return 0;
    uint64_t *buf = mem;
    uint64_t *tmp = mem + n;

    for (uint32_t i = 0u; i < n; i++) {
        uint64_t u;
        memcpy(&u, el + (size_t)i * 8u, 8u);
        const uint64_t mask = (uint64_t)(-(int64_t)(u >> 63)) | UINT64_C(0x8000000000000000);
        buf[i] = (u ^ mask) ^ flipDesc;
    }

    uint64_t *src = buf;
    uint64_t *dst = tmp;
    for (uint32_t pass = 0u; pass < 8u; pass++) {
        uint32_t *h = hist[pass];
        const uint32_t shift = pass * 8u;
        const uint32_t b0 = (uint32_t)((src[0] >> shift) & 0xFFu);
        if (h[b0] == n) continue;
        uint32_t sum = 0u;
        for (uint32_t j = 0u; j < 256u; j++) {
            uint32_t c = h[j];
            h[j] = sum;
            sum += c;
        }
        for (uint32_t i = 0u; i < n; i++) {
            const uint64_t v = src[i];
            dst[h[(uint32_t)((v >> shift) & 0xFFu)]++] = v;
        }
        uint64_t *sw = src; src = dst; dst = sw;
    }

    for (uint32_t i = 0u; i < n; i++) {
        const uint64_t key = src[i] ^ flipDesc;
        const uint64_t mask = ((key >> 63) - 1ULL) | UINT64_C(0x8000000000000000);
        const uint64_t u = key ^ mask;
        memcpy(el + (size_t)i * 8u, &u, 8u);
    }
    free(mem);
    return 1;
}

#define CH_SORT_STACK_ITEMS 24u

/* Array.prototype.sort and toSorted (`kind`) for an array with dense storage and no holes, and a
 * comparator that is a plain closure of the active realm, or no comparator when all elements are
 * strings. Returns CH_DISPATCH_FALLBACK, with nothing done, when Swift must run the builtin.
 *
 * The values stay in a ChRootBlock during the sort, at places that do not change: the sort moves
 * only items with their indexes. An error from the comparator leaves the array as it was. */
static __attribute__((noinline)) int32_t ch_interp_array_sort(ChVmState *vm, ChCallFrame *fp, const uint32_t *ip, uint32_t kind, uint64_t thisVal, const uint64_t *args, uint32_t argc, uint64_t *out) {
    CH_MARK_DIRECT_UNSTAMPED(vm);
    if (vm->hasFuelLimit != 0 || !ch_is_object(thisVal)) return CH_DISPATCH_FALLBACK;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return CH_DISPATCH_FALLBACK;
    const uint8_t *cage = vm->cageBase;
    ChArrayCell ac;
    memcpy(&ac, cage + off, sizeof(ac));
    ChInterpDense src;
    if (ac.header.kind != CH_CELL_ARRAY || (ac.header.flags & (CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)) != 0 ||
        !ch_interp_dense(cage, &ac, &src) || src.len > (1u << 26)) {
        return CH_DISPATCH_FALLBACK;
    }
    const uint32_t len = src.len;
    const int inPlace = kind == CH_NATIVE_FAST_ARRAY_SORT;
    const uint64_t cmp = argc > 0u ? args[0] : CH_ETAG_UNDEFINED;
    uint32_t fnId = 0u;
    if (cmp != CH_ETAG_UNDEFINED) {
        if (!ch_is_closure(cmp) || ch_as_ptr(cmp) == 0u || vm->hostCallDepth >= vm->hostCallDepthMax ||
            ch_interp_nested_call_overflows(vm)) {
            return CH_DISPATCH_FALLBACK;
        }
        fnId = ch_interp_prepare_closure_target(vm, fp, ip, ch_as_ptr(cmp), CH_FLAG_CLASS_CTOR, 1);
        if (fnId == UINT32_MAX) return CH_DISPATCH_FALLBACK;
        if ((vm->funcs[fnId].pad0 & CH_FUNC_FLAG_COLD) != 0u && len >= 4u) {
            ch_sync_before_slow(vm, fp, ip);
            if (vm->ops.prepareFunc(vm, fnId, 1u) != CH_DISPATCH_OK) return CH_DISPATCH_FALLBACK;
        }
        /* Direct O(n) LSD radix sort for pure numeric `(a, b) => a - b` / `b - a` on large dense arrays. */
        int desc = 0;
        if (inPlace && len >= 128u && ch_sort_is_direct_num_sub(&vm->funcs[fnId], &desc)) {
            uint8_t *wCage = vm->cageBase;
            memcpy(&ac, wCage + off, sizeof(ac));
            if (ch_interp_dense(wCage, &ac, &src) && src.len == len) {
                uint8_t *el = wCage + ac.storage + (src.isDouble ? sizeof(ChDoubleArrayCell) : sizeof(ChSmallValueArrayCell));
                if (src.isDouble ? ch_sort_radix_double_in_place(el, len, desc) : ch_sort_radix_smi_in_place(el, len, desc)) {
                    *out = thisVal;
                    return CH_DISPATCH_OK;
                }
            }
        }
        /* Every call uses the same frame (fp + 1) and registers, so one check covers them all. */
        if (fp + 1 >= vm->frameEnd || fp->regs + vm->funcs[fp->fnId].numRegs + 2u + vm->funcs[fnId].numRegs > vm->regEnd) {
            return CH_DISPATCH_FALLBACK;
        }
    } else if (src.isDouble) {
        return CH_DISPATCH_FALLBACK;
    }
    cage = vm->cageBase;
    memcpy(&ac, cage + off, sizeof(ac));
    if (!ch_interp_dense(cage, &ac, &src) || src.len != len ||
        (!src.isDouble && !ch_interp_svs_packed(src.el, 0u, src.len))) {
        return CH_DISPATCH_FALLBACK;
    }

    /* slots: the array (then the result of toSorted), the comparator, and the values. */
    uint64_t stackSlots[2u + CH_SORT_STACK_ITEMS];
    ChSortItem stackItems[CH_SORT_STACK_ITEMS + CH_SORT_STACK_ITEMS / 2u];
    uint32_t stackRuns[2];
    uint64_t *slots = stackSlots;
    ChSortItem *items = stackItems;
    uint32_t *runs = stackRuns;
    void *heapBuf = NULL;
    if (len > CH_SORT_STACK_ITEMS) {
        const size_t itemBytes = ((size_t)len + len / 2u + 1u) * sizeof(ChSortItem);
        const size_t slotBytes = ((size_t)len + 2u) * sizeof(uint64_t);
        heapBuf = malloc(itemBytes + slotBytes + ((size_t)len / 32u + 2u) * sizeof(uint32_t));
        if (heapBuf == NULL) return CH_DISPATCH_FALLBACK;
        items = (ChSortItem *)heapBuf;
        slots = (uint64_t *)(void *)((uint8_t *)heapBuf + itemBytes);
        runs = (uint32_t *)(void *)((uint8_t *)heapBuf + itemBytes + slotBytes);
    }
    ChSortItem *tmp = items + len;
    uint64_t *vals = slots + 2;
    slots[0] = thisVal;
    slots[1] = cmp;

    /* The `undefined` values go to the end with no comparison. */
    cage = vm->cageBase;
    memcpy(&ac, cage + off, sizeof(ac));
    (void)ch_interp_dense(cage, &ac, &src);
    uint32_t n = 0u;
    if (src.isDouble) {
        for (; n < len; n++) {
            double d;
            memcpy(&d, src.el + (size_t)n * 8u, 8);
            vals[n] = ch_f64_to_u64(d);
        }
    } else {
        for (uint32_t i = 0u; i < len; i++) {
            uint32_t sv;
            memcpy(&sv, src.el + (size_t)i * 4u, 4);
            if (sv != CH_SV_UNDEFINED) vals[n++] = ch_unpack_sv(cage, sv);
        }
    }

    int32_t st = CH_DISPATCH_OK;
    ch_sync_before_slow(vm, fp, ip);
    ChRootBlock block = { vm->cRootChain, slots, 2u + n, 0u };
    vm->cRootChain = &block;
    int ranCode = 0;
    if (cmp == CH_ETAG_UNDEFINED) {
        for (uint32_t i = 0u; i < n; i++) {
            uint8_t flags;
            if (!ch_interp_str_bytes(cage, vals[i], &items[i].key.bytes, &items[i].len, &flags)) {
                st = CH_DISPATCH_FALLBACK;
                goto done;
            }
            items[i].idx = i;
        }
        ch_sort_items_strings(items, n, tmp, runs);
    } else if (ch_sort_number_keys(vm, &vm->funcs[fnId], vals, n, items)) {
        ch_sort_items_numbers(items, n, tmp, runs);
    } else {
        for (uint32_t i = 0u; i < n; i++) items[i].idx = i;
        ChSortCalls calls = { vm, &slots[1], vals, fnId, CH_DISPATCH_OK, 0, 0u };
        if (ch_sort_items_calls(&calls, items, n, tmp, runs) < 0) {
            st = calls.status;
            goto done;
        }
        ranCode = calls.ranCode;
    }
    if (inPlace && !ranCode && n == len) {
        ch_sort_store_in_place(vm, off, items, n, tmp);
        *out = thisVal;
        goto done;
    }
    {
        /* Put the values in their order. `tmp` has room for `len` values. */
        uint64_t *sorted = (uint64_t *)(void *)tmp;
        for (uint32_t i = 0u; i < n; i++) sorted[i] = vals[items[i].idx];
        memcpy(vals, sorted, (size_t)n * sizeof(uint64_t));
        for (uint32_t i = n; i < len; i++) vals[i] = CH_ETAG_UNDEFINED;
        block.count = 2u + len;
    }
    if (inPlace) {
        /* The comparator can have changed the array, so each store looks at it again. */
        for (uint32_t i = 0u; i < len && st == CH_DISPATCH_OK; i++) {
            if (!ch_set_elem_fast(vm, slots[0], ch_f64_to_u64_nonan((double)i), vals[i])) {
                st = vm->ops.setIndexStrict(vm, slots[0], i, vals[i]);
            }
        }
    } else {
        st = ch_interp_iter_new_result(vm, len, 0, &slots[0]);
        for (uint32_t i = 0u; i < len && st == CH_DISPATCH_OK; i++) {
            if (!ch_array_push_fast(vm, slots[0], vals[i])) st = vm->ops.arrayPush(vm, slots[0], vals[i]);
        }
    }
    if (st == CH_DISPATCH_OK) *out = slots[0];
done:
    vm->cRootChain = block.prev;
    vm->fp = fp;
    free(heapBuf);
    return st;
}
