/*
 * Native C11 ASCII ECMAScript RegExp engine for Chamois.
 *
 * Three-tier execution on ASCII inputs (with automatic fallback to ICU for
 * non-ASCII inputs or unsupported Unicode/lookbehind patterns):
 *   Tier 0: Literal / icase-literal / class+ / never-match fast paths (memchr/memmem),
 *           and linear patterns, which need no backtracking (`ChReLinear`).
 *   Tier 1: Bounded 255-state pre-compiled ASCII DFA (O(N) table lookup), with a
 *           64-state bit-parallel Glushkov NFA fallback (zero DFA state explosion,
 *           supports lazy quantifiers and larger bounded repeats in O(N) time).
 *   Tier 2: Compact bytecode backtracking VM with fused repeat loops,
 *           required-literal / first-byte pre-filters, and exact ECMA-262
 *           leftmost-first, capture-reset, and zero-length RepeatMatcher semantics.
 */

#include "RegExpABI.h"

#include <limits.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <windows.h>
#else
#include <pthread.h>
#endif
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#define CH_RE_INF UINT32_MAX
#define CH_RE_MAX_LOOPS 64
#define CH_RE_MAX_LOOKAHEAD_DEPTH 16
#define CH_RE_MAX_ALL_CAPTURES 1024
#define CH_RE_DFA_MAX_NFA 128
#define CH_RE_DFA_MAX_STATES 255
#define CH_RE_DFA_DEAD 0xFFu
/* A pattern can need a time that is exponential in the length of the text. ICU, which runs a match that
 * reaches the limit, is not faster for such patterns, so the limit is only a last stop. */
#define CH_RE_DEFAULT_MAX_STEPS 2000000000
/* The same is true for this number of backtracking points: at its own limit, ICU finds no match. */
#define CH_RE_MAX_BACKTRACK (1u << 23)

/* ============================================================================
 * ASCII Character Classification & 128-bit Bitmask Helpers
 * ============================================================================ */

static inline int ch_re_is_word(uint8_t c) {
    return (c >= '0' && c <= '9') ||
           (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z') ||
           c == '_';
}

static inline int ch_re_is_space(uint8_t c) {
    return c == ' ' || (c >= 0x09 && c <= 0x0D);
}

static inline int ch_re_is_line_term(uint8_t c) {
    return c == '\n' || c == '\r';
}

static inline uint8_t ch_re_ascii_lower(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + 32) : c;
}

static inline int ch_re_hex_val(uint8_t c) {
    if (c >= '0' && c <= '9') return (int)(c - '0');
    if (c >= 'a' && c <= 'f') return (int)(c - 'a' + 10);
    if (c >= 'A' && c <= 'F') return (int)(c - 'A' + 10);
    return -1;
}

static inline void mask_clear(uint64_t m[2]) {
    m[0] = 0;
    m[1] = 0;
}

static inline void mask_set_all(uint64_t m[2]) {
    m[0] = UINT64_MAX;
    m[1] = UINT64_MAX;
}

static inline void mask_set(uint64_t m[2], uint8_t c) {
    if (c < 128) {
        m[c >> 6] |= (uint64_t)1u << (c & 63u);
    }
}

static inline int mask_test(const uint64_t m[2], uint8_t c) {
    if (c >= 128) return 0;
    return (int)((m[c >> 6] >> (c & 63u)) & 1u);
}

/* Find the first byte offset >= pos in s[0..len) whose ASCII byte is in bitmask m[2],
 * or return len if none matches. Uses 5-instruction ARM64 NEON 128-bit lookup (16 bytes/iter). */
static inline size_t ch_re_find_mask(const uint64_t m[2], const uint8_t *s, size_t len, size_t pos) {
#if defined(__aarch64__)
    if (len - pos >= 16u) {
        uint8_t mb[16];
        memcpy(mb, m, 16u);
        uint8x16_t v_mask = vld1q_u8(mb);
        static const uint8_t bitlut_arr[16] = {1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0};
        uint8x16_t v_bitlut = vld1q_u8(bitlut_arr);
        uint8x16_t v_7 = vdupq_n_u8(7u);
        while (pos + 16u <= len) {
            uint8x16_t chunk = vld1q_u8(s + pos);
            uint8x16_t mbyte = vqtbl1q_u8(v_mask, vshrq_n_u8(chunk, 3));
            uint8x16_t bit = vqtbl1q_u8(v_bitlut, vandq_u8(chunk, v_7));
            uint8x16_t hit = vtstq_u8(mbyte, bit);
            if (vmaxvq_u8(hit) != 0) {
                uint64_t lo64 = vgetq_lane_u64(vreinterpretq_u64_u8(hit), 0);
                if (lo64 != 0) return pos + (size_t)(__builtin_ctzll(lo64) >> 3);
                uint64_t hi64 = vgetq_lane_u64(vreinterpretq_u64_u8(hit), 1);
                return pos + 8u + (size_t)(__builtin_ctzll(hi64) >> 3);
            }
            pos += 16u;
        }
    }
#endif
    while (pos < len && !mask_test(m, s[pos])) pos++;
    return pos;
}

/* Advance pos while s[pos] is in bitmask m[2] (up to limit), 16 bytes at a time on ARM64 NEON. */
static inline size_t ch_re_skip_mask(const uint64_t m[2], const uint8_t *s, size_t limit, size_t pos) {
#if defined(__aarch64__)
    if (limit - pos >= 16u) {
        uint8_t mb[16];
        memcpy(mb, m, 16u);
        uint8x16_t v_mask = vld1q_u8(mb);
        static const uint8_t bitlut_arr[16] = {1, 2, 4, 8, 16, 32, 64, 128, 0, 0, 0, 0, 0, 0, 0, 0};
        uint8x16_t v_bitlut = vld1q_u8(bitlut_arr);
        uint8x16_t v_7 = vdupq_n_u8(7u);
        while (pos + 16u <= limit) {
            uint8x16_t chunk = vld1q_u8(s + pos);
            uint8x16_t mbyte = vqtbl1q_u8(v_mask, vshrq_n_u8(chunk, 3));
            uint8x16_t bit = vqtbl1q_u8(v_bitlut, vandq_u8(chunk, v_7));
            uint8x16_t miss = vmvnq_u8(vtstq_u8(mbyte, bit));
            if (vmaxvq_u8(miss) != 0) {
                uint64_t lo64 = vgetq_lane_u64(vreinterpretq_u64_u8(miss), 0);
                if (lo64 != 0) return pos + (size_t)(__builtin_ctzll(lo64) >> 3);
                uint64_t hi64 = vgetq_lane_u64(vreinterpretq_u64_u8(miss), 1);
                return pos + 8u + (size_t)(__builtin_ctzll(hi64) >> 3);
            }
            pos += 16u;
        }
    }
#endif
    while (pos < limit && mask_test(m, s[pos])) pos++;
    return pos;
}

static inline void mask_or(uint64_t dst[2], const uint64_t src[2]) {
    dst[0] |= src[0];
    dst[1] |= src[1];
}

static inline void mask_invert(uint64_t m[2]) {
    m[0] = ~m[0];
    m[1] = ~m[1];
}

static inline void mask_add_char(uint64_t m[2], uint32_t cp, int icase) {
    if (cp >= 128) return;
    uint8_t c = (uint8_t)cp;
    mask_set(m, c);
    if (icase) {
        if (c >= 'A' && c <= 'Z') mask_set(m, (uint8_t)(c + 32));
        else if (c >= 'a' && c <= 'z') mask_set(m, (uint8_t)(c - 32));
    }
}

static inline void mask_add_range(uint64_t m[2], uint32_t lo, uint32_t hi, int icase) {
    if (lo >= 128) return;
    if (hi > 127) hi = 127;
    for (uint32_t c = lo; c <= hi; c++) {
        mask_add_char(m, c, icase);
    }
}

static inline void mask_add_digit(uint64_t m[2]) {
    mask_add_range(m, '0', '9', 0);
}

static inline void mask_add_word(uint64_t m[2]) {
    mask_add_range(m, '0', '9', 0);
    mask_add_range(m, 'A', 'Z', 0);
    mask_add_range(m, 'a', 'z', 0);
    mask_set(m, '_');
}

static inline void mask_add_space(uint64_t m[2]) {
    mask_set(m, ' ');
    for (uint8_t c = 0x09; c <= 0x0D; c++) mask_set(m, c);
}

static inline void mask_add_dot(uint64_t m[2], int dotall) {
    /* Keep a line terminator that is already in the mask: /\s|.+?/ can start at one. */
    m[0] |= dotall ? UINT64_MAX : ~(((uint64_t)1u << '\n') | ((uint64_t)1u << '\r'));
    m[1] = UINT64_MAX;
}

static inline int mask_is_all(const uint64_t m[2]) {
    return m[0] == UINT64_MAX && m[1] == UINT64_MAX;
}

static inline int mask_is_empty(const uint64_t m[2]) {
    return m[0] == 0 && m[1] == 0;
}

static inline int mask_single_byte(const uint64_t m[2]) {
    int c0 = __builtin_popcountll(m[0]);
    int c1 = __builtin_popcountll(m[1]);
    if (c0 + c1 != 1) return -1;
    if (c0 == 1) return __builtin_ctzll(m[0]);
    return 64 + __builtin_ctzll(m[1]);
}

/* ============================================================================
 * AST Representation
 * ============================================================================ */

typedef enum {
    NODE_EMPTY = 0,
    NODE_FAIL,
    NODE_CHAR,      /* val = code unit (0..0xFFFF), flags = effective modifiers */
    NODE_DOT,       /* flags = effective modifiers (dotAll) */
    NODE_CLASS,     /* val = class_idx */
    NODE_BOL,       /* flags = effective modifiers (multiline) */
    NODE_EOL,       /* flags = effective modifiers (multiline) */
    NODE_WB,        /* \b */
    NODE_NWB,       /* \B */
    NODE_BACKREF,   /* val = cap_idx (or bitmask when greedy==1), flags = effective modifiers */
    NODE_SEQ,       /* child = first, next links siblings */
    NODE_ALT,       /* child = first branch, next links branches */
    NODE_CAPTURE,   /* val = cap_idx (1..1023), child = inner */
    NODE_QUANT,     /* child = inner, min, max, greedy */
    NODE_LOOKAHEAD, /* child = inner, val = positive (1/0) */
    NODE_LOOKBEHIND,/* child = inner, val = positive (1/0) */
} ReNodeKind;

typedef struct {
    ReNodeKind kind;
    int32_t child;
    int32_t next;
    uint32_t min_rep;
    uint32_t max_rep;
    int32_t val;      /* char code unit / class_idx / cap_idx or mask / positive */
    int32_t cap_lo;   /* lowest capture group index inside subtree (0 if none) */
    int32_t cap_hi;   /* highest capture group index inside subtree (0 if none) */
    uint8_t greedy;   /* also marks bitmask backref on NODE_BACKREF */
    uint8_t can_empty;
    uint8_t flags;    /* effective CH_RE_FLAG_{ICASE,MULTILINE,DOTALL} at parse time */
} ReNode;

/* The code units from lo to hi. */
typedef struct {
    uint16_t lo;
    uint16_t hi;
} ReRange;

/* The non-ASCII code units of a class. RE_NA_COMPLEX needs the wide program or ICU, and only a wide
 * program (ChRegex.wide) has RE_NA_RANGES. */
#define RE_NA_NONE 0u
#define RE_NA_ALL 1u
#define RE_NA_SPACE 2u     /* the spaces of \s */
#define RE_NA_NOT_SPACE 3u
#define RE_NA_COMPLEX 4u
#define RE_NA_RANGES 5u    /* sorted ranges without overlap */

typedef struct {
    uint64_t m[2];
    uint8_t non_ascii_mode; /* RE_NA_... */
    uint32_t range_count;
    ReRange *ranges;
} ReMask;

typedef struct {
    const uint8_t *pat;
    size_t len;
    size_t pos;
    uint8_t flags;
    int32_t total_captures; /* counted in pass 1 (excluding group 0) */
    int32_t cur_capture;
    int failed;
    int has_non_ascii_fail;
    int has_non_ascii_char;
    int has_modifiers;
    int has_lookbehind;
    int has_named_captures;
    int wide; /* parse for the wide program: classes keep their non-ASCII code units as ranges */
    uint32_t cap_name_off[CH_RE_MAX_CAPTURES];
    uint32_t cap_name_len[CH_RE_MAX_CAPTURES];

    ReNode *nodes;
    int32_t node_count;
    int32_t node_cap;

    ReMask *masks;
    int32_t mask_count;
    int32_t mask_cap;
} ReParser;

static int32_t parser_alloc_node(ReParser *p, ReNodeKind kind) {
    if (p->failed) return -1;
    if (p->node_count >= 8192) {
        p->failed = 1;
        return -1;
    }
    if (p->node_count >= p->node_cap) {
        int32_t ncap = p->node_cap ? p->node_cap * 2 : 64;
        ReNode *nn = (ReNode *)realloc(p->nodes, (size_t)ncap * sizeof(ReNode));
        if (!nn) {
            p->failed = 1;
            return -1;
        }
        p->nodes = nn;
        p->node_cap = ncap;
    }
    int32_t id = p->node_count++;
    memset(&p->nodes[id], 0, sizeof(ReNode));
    p->nodes[id].kind = kind;
    p->nodes[id].child = -1;
    p->nodes[id].next = -1;
    p->nodes[id].flags = p->flags;
    return id;
}

static int32_t parser_add_mask_na(ReParser *p, const uint64_t m[2], uint8_t na_mode) {
    if (p->failed) return -1;
    for (int32_t i = 0; i < p->mask_count; i++) {
        if (p->masks[i].m[0] == m[0] && p->masks[i].m[1] == m[1] && p->masks[i].non_ascii_mode == na_mode) return i;
    }
    if (p->mask_count >= 512) {
        p->failed = 1;
        return -1;
    }
    if (p->mask_count >= p->mask_cap) {
        int32_t ncap = p->mask_cap ? p->mask_cap * 2 : 16;
        ReMask *nm = (ReMask *)realloc(p->masks, (size_t)ncap * sizeof(ReMask));
        if (!nm) {
            p->failed = 1;
            return -1;
        }
        p->masks = nm;
        p->mask_cap = ncap;
    }
    int32_t id = p->mask_count++;
    p->masks[id].m[0] = m[0];
    p->masks[id].m[1] = m[1];
    p->masks[id].non_ascii_mode = na_mode;
    p->masks[id].range_count = 0u;
    p->masks[id].ranges = NULL;
    return id;
}

static void free_masks(ReMask *masks, int32_t count) {
    for (int32_t i = 0; i < count; i++) free(masks[i].ranges);
    free(masks);
}

/* A set of non-ASCII code units while the parser reads a class for the wide program. */
typedef struct {
    ReRange *items;
    uint32_t count;
    uint32_t cap;
} ReRangeSet;

static void ranges_add(ReParser *p, ReRangeSet *set, uint32_t lo, uint32_t hi) {
    if (lo < 0x80u) lo = 0x80u;
    if (hi < lo) return;
    if (set->count == set->cap) {
        const uint32_t cap = set->cap ? set->cap * 2u : 16u;
        ReRange *items = cap <= 65536u ? (ReRange *)realloc(set->items, (size_t)cap * sizeof(ReRange)) : NULL;
        if (!items) {
            p->failed = 1;
            return;
        }
        set->items = items;
        set->cap = cap;
    }
    set->items[set->count++] = (ReRange){ (uint16_t)lo, (uint16_t)hi };
}

/* The non-ASCII code units of `ch_re_is_unicode_space`. */
static const ReRange re_space_ranges[] = {
    { 0x00A0, 0x00A0 }, { 0x1680, 0x1680 }, { 0x2000, 0x200A }, { 0x2028, 0x2029 },
    { 0x202F, 0x202F }, { 0x205F, 0x205F }, { 0x3000, 0x3000 }, { 0xFEFF, 0xFEFF },
};

/* Adds the non-ASCII code units of a shorthand class (\s, \S, \D, \W). */
static void ranges_add_mode(ReParser *p, ReRangeSet *set, uint8_t mode) {
    const uint32_t n = (uint32_t)(sizeof(re_space_ranges) / sizeof(re_space_ranges[0]));
    if (mode == RE_NA_ALL) {
        ranges_add(p, set, 0x80u, 0xFFFFu);
    } else if (mode == RE_NA_SPACE) {
        for (uint32_t i = 0; i < n; i++) ranges_add(p, set, re_space_ranges[i].lo, re_space_ranges[i].hi);
    } else if (mode == RE_NA_NOT_SPACE) {
        uint32_t next = 0x80u;
        for (uint32_t i = 0; i < n; i++) {
            ranges_add(p, set, next, (uint32_t)re_space_ranges[i].lo - 1u);
            next = (uint32_t)re_space_ranges[i].hi + 1u;
        }
        ranges_add(p, set, next, 0xFFFFu);
    }
}

static int compare_ranges(const void *a, const void *b) {
    return (int)((const ReRange *)a)->lo - (int)((const ReRange *)b)->lo;
}

/* Sorts the ranges and joins the ones that touch. */
static void ranges_normalize(ReRangeSet *set) {
    if (set->count < 2u) return;
    qsort(set->items, set->count, sizeof(ReRange), compare_ranges);
    uint32_t n = 0u;
    for (uint32_t i = 1u; i < set->count; i++) {
        const ReRange r = set->items[i];
        if ((uint32_t)r.lo <= (uint32_t)set->items[n].hi + 1u) {
            if (r.hi > set->items[n].hi) set->items[n].hi = r.hi;
        } else {
            set->items[++n] = r;
        }
    }
    set->count = n + 1u;
}

/* All non-ASCII code units that are not in the set. The set must be normalized. */
static void ranges_invert(ReParser *p, ReRangeSet *set) {
    ReRangeSet inv = { NULL, 0u, 0u };
    uint32_t next = 0x80u;
    for (uint32_t i = 0u; i < set->count; i++) {
        if (set->items[i].lo > next) ranges_add(p, &inv, next, (uint32_t)set->items[i].lo - 1u);
        next = (uint32_t)set->items[i].hi + 1u;
    }
    if (next <= 0xFFFFu) ranges_add(p, &inv, next, 0xFFFFu);
    free(set->items);
    *set = inv;
}

/* Canonicalize of ECMA-262 for the flag i without u or v, for the non-ASCII code units: `lo`, `lo + step`,
 * ... through `hi` become `code unit + delta`, and all others stay the same. These are the results of
 * String.prototype.toUpperCase that are one code unit and not ASCII (Unicode 16 and 17 have the same
 * list). No result is the start of a different run, and the runs are in order. */
typedef struct {
    uint16_t lo, hi, step;
    int32_t delta;
} ReCaseRun;

static const ReCaseRun re_case_runs[] = {
    {0x00B5,0x00B5,1,743}, {0x00E0,0x00F6,1,-32}, {0x00F8,0x00FE,1,-32}, {0x00FF,0x00FF,1,121}, {0x0101,0x012F,2,-1},
    {0x0133,0x0137,2,-1}, {0x013A,0x0148,2,-1}, {0x014B,0x0177,2,-1}, {0x017A,0x017E,2,-1}, {0x0180,0x0180,1,195},
    {0x0183,0x0185,2,-1}, {0x0188,0x0188,1,-1}, {0x018C,0x018C,1,-1}, {0x0192,0x0192,1,-1}, {0x0195,0x0195,1,97},
    {0x0199,0x0199,1,-1}, {0x019A,0x019A,1,163}, {0x019B,0x019B,1,42561}, {0x019E,0x019E,1,130}, {0x01A1,0x01A5,2,-1},
    {0x01A8,0x01A8,1,-1}, {0x01AD,0x01AD,1,-1}, {0x01B0,0x01B0,1,-1}, {0x01B4,0x01B6,2,-1}, {0x01B9,0x01B9,1,-1},
    {0x01BD,0x01BD,1,-1}, {0x01BF,0x01BF,1,56}, {0x01C5,0x01C5,1,-1}, {0x01C6,0x01C6,1,-2}, {0x01C8,0x01C8,1,-1},
    {0x01C9,0x01C9,1,-2}, {0x01CB,0x01CB,1,-1}, {0x01CC,0x01CC,1,-2}, {0x01CE,0x01DC,2,-1}, {0x01DD,0x01DD,1,-79},
    {0x01DF,0x01EF,2,-1}, {0x01F2,0x01F2,1,-1}, {0x01F3,0x01F3,1,-2}, {0x01F5,0x01F5,1,-1}, {0x01F9,0x021F,2,-1},
    {0x0223,0x0233,2,-1}, {0x023C,0x023C,1,-1}, {0x023F,0x0240,1,10815}, {0x0242,0x0242,1,-1}, {0x0247,0x024F,2,-1},
    {0x0250,0x0250,1,10783}, {0x0251,0x0251,1,10780}, {0x0252,0x0252,1,10782}, {0x0253,0x0253,1,-210},
    {0x0254,0x0254,1,-206}, {0x0256,0x0257,1,-205}, {0x0259,0x0259,1,-202}, {0x025B,0x025B,1,-203},
    {0x025C,0x025C,1,42319}, {0x0260,0x0260,1,-205}, {0x0261,0x0261,1,42315}, {0x0263,0x0263,1,-207},
    {0x0264,0x0264,1,42343}, {0x0265,0x0265,1,42280}, {0x0266,0x0266,1,42308}, {0x0268,0x0268,1,-209},
    {0x0269,0x0269,1,-211}, {0x026A,0x026A,1,42308}, {0x026B,0x026B,1,10743}, {0x026C,0x026C,1,42305},
    {0x026F,0x026F,1,-211}, {0x0271,0x0271,1,10749}, {0x0272,0x0272,1,-213}, {0x0275,0x0275,1,-214},
    {0x0277,0x0277,1,42342}, {0x027C,0x027C,1,42342}, {0x027D,0x027D,1,10727}, {0x0280,0x0280,1,-218},
    {0x0282,0x0282,1,42307}, {0x0283,0x0283,1,-218}, {0x0287,0x0287,1,42282}, {0x0288,0x0288,1,-218},
    {0x0289,0x0289,1,-69}, {0x028A,0x028B,1,-217}, {0x028C,0x028C,1,-71}, {0x0292,0x0292,1,-219},
    {0x029D,0x029D,1,42261}, {0x029E,0x029E,1,42258}, {0x0345,0x0345,1,84}, {0x0371,0x0373,2,-1},
    {0x0377,0x0377,1,-1}, {0x037B,0x037D,1,130}, {0x03AC,0x03AC,1,-38}, {0x03AD,0x03AF,1,-37}, {0x03B1,0x03C1,1,-32},
    {0x03C2,0x03C2,1,-31}, {0x03C3,0x03CB,1,-32}, {0x03CC,0x03CC,1,-64}, {0x03CD,0x03CE,1,-63}, {0x03D0,0x03D0,1,-62},
    {0x03D1,0x03D1,1,-57}, {0x03D5,0x03D5,1,-47}, {0x03D6,0x03D6,1,-54}, {0x03D7,0x03D7,1,-8}, {0x03D9,0x03EF,2,-1},
    {0x03F0,0x03F0,1,-86}, {0x03F1,0x03F1,1,-80}, {0x03F2,0x03F2,1,7}, {0x03F3,0x03F3,1,-116}, {0x03F5,0x03F5,1,-96},
    {0x03F8,0x03F8,1,-1}, {0x03FB,0x03FB,1,-1}, {0x0430,0x044F,1,-32}, {0x0450,0x045F,1,-80}, {0x0461,0x0481,2,-1},
    {0x048B,0x04BF,2,-1}, {0x04C2,0x04CE,2,-1}, {0x04CF,0x04CF,1,-15}, {0x04D1,0x052F,2,-1}, {0x0561,0x0586,1,-48},
    {0x10D0,0x10FA,1,3008}, {0x10FD,0x10FF,1,3008}, {0x13F8,0x13FD,1,-8}, {0x1C80,0x1C80,1,-6254},
    {0x1C81,0x1C81,1,-6253}, {0x1C82,0x1C82,1,-6244}, {0x1C83,0x1C84,1,-6242}, {0x1C85,0x1C85,1,-6243},
    {0x1C86,0x1C86,1,-6236}, {0x1C87,0x1C87,1,-6181}, {0x1C88,0x1C88,1,35266}, {0x1C8A,0x1C8A,1,-1},
    {0x1D79,0x1D79,1,35332}, {0x1D7D,0x1D7D,1,3814}, {0x1D8E,0x1D8E,1,35384}, {0x1E01,0x1E95,2,-1},
    {0x1E9B,0x1E9B,1,-59}, {0x1EA1,0x1EFF,2,-1}, {0x1F00,0x1F07,1,8}, {0x1F10,0x1F15,1,8}, {0x1F20,0x1F27,1,8},
    {0x1F30,0x1F37,1,8}, {0x1F40,0x1F45,1,8}, {0x1F51,0x1F57,2,8}, {0x1F60,0x1F67,1,8}, {0x1F70,0x1F71,1,74},
    {0x1F72,0x1F75,1,86}, {0x1F76,0x1F77,1,100}, {0x1F78,0x1F79,1,128}, {0x1F7A,0x1F7B,1,112}, {0x1F7C,0x1F7D,1,126},
    {0x1FB0,0x1FB1,1,8}, {0x1FBE,0x1FBE,1,-7205}, {0x1FD0,0x1FD1,1,8}, {0x1FE0,0x1FE1,1,8}, {0x1FE5,0x1FE5,1,7},
    {0x214E,0x214E,1,-28}, {0x2170,0x217F,1,-16}, {0x2184,0x2184,1,-1}, {0x24D0,0x24E9,1,-26}, {0x2C30,0x2C5F,1,-48},
    {0x2C61,0x2C61,1,-1}, {0x2C65,0x2C65,1,-10795}, {0x2C66,0x2C66,1,-10792}, {0x2C68,0x2C6C,2,-1},
    {0x2C73,0x2C73,1,-1}, {0x2C76,0x2C76,1,-1}, {0x2C81,0x2CE3,2,-1}, {0x2CEC,0x2CEE,2,-1}, {0x2CF3,0x2CF3,1,-1},
    {0x2D00,0x2D25,1,-7264}, {0x2D27,0x2D27,1,-7264}, {0x2D2D,0x2D2D,1,-7264}, {0xA641,0xA66D,2,-1},
    {0xA681,0xA69B,2,-1}, {0xA723,0xA72F,2,-1}, {0xA733,0xA76F,2,-1}, {0xA77A,0xA77C,2,-1}, {0xA77F,0xA787,2,-1},
    {0xA78C,0xA78C,1,-1}, {0xA791,0xA793,2,-1}, {0xA794,0xA794,1,48}, {0xA797,0xA7A9,2,-1}, {0xA7B5,0xA7C3,2,-1},
    {0xA7C8,0xA7CA,2,-1}, {0xA7CD,0xA7DB,2,-1}, {0xA7F6,0xA7F6,1,-1}, {0xAB4B,0xAB4C,1,33}, {0xAB53,0xAB53,1,-928},
    {0xAB70,0xABBF,1,-38864}, {0xFF41,0xFF5A,1,-32},
};
#define RE_CASE_RUN_COUNT (sizeof(re_case_runs) / sizeof(re_case_runs[0]))

static uint32_t re_canonicalize(uint32_t cu) {
    size_t lo = 0, hi = RE_CASE_RUN_COUNT;
    while (lo < hi) {
        const size_t mid = (lo + hi) / 2u;
        if (re_case_runs[mid].hi < cu) lo = mid + 1u;
        else hi = mid;
    }
    if (lo == RE_CASE_RUN_COUNT) return cu;
    const ReCaseRun *r = &re_case_runs[lo];
    return cu >= r->lo && (cu - r->lo) % r->step == 0u ? (uint32_t)((int32_t)cu + r->delta) : cu;
}

/* Whether a normalized set has the code unit. */
static int ranges_have(const ReRangeSet *set, uint32_t cu) {
    uint32_t lo = 0u, hi = set->count;
    while (lo < hi) {
        const uint32_t mid = (lo + hi) / 2u;
        if (set->items[mid].hi < cu) lo = mid + 1u;
        else hi = mid;
    }
    return lo < set->count && set->items[lo].lo <= cu;
}

/* Adds all code units that the flag i makes equal to a code unit of the normalized set: first the
 * canonical ones, then all that have one of these as their canonical code unit. */
static void ranges_close_over_case(ReParser *p, ReRangeSet *set) {
    for (int pass = 0; pass < 2 && !p->failed; pass++) {
        ReRangeSet more = { NULL, 0u, 0u };
        for (size_t i = 0; i < RE_CASE_RUN_COUNT; i++) {
            const ReCaseRun r = re_case_runs[i];
            for (uint32_t cu = r.lo; cu <= r.hi; cu += r.step) {
                const uint32_t canonical = (uint32_t)((int32_t)cu + r.delta);
                const uint32_t from = pass == 0 ? cu : canonical, to = pass == 0 ? canonical : cu;
                if (ranges_have(set, from) && !ranges_have(set, to)) ranges_add(p, &more, to, to);
            }
        }
        for (uint32_t i = 0u; i < more.count; i++) ranges_add(p, set, more.items[i].lo, more.items[i].hi);
        free(more.items);
        ranges_normalize(set);
    }
}

/* The class of the ASCII mask `m` and the non-ASCII set, which this function takes. */
static int32_t parser_add_wide_mask(ReParser *p, const uint64_t m[2], ReRangeSet *set) {
    const uint32_t n = set->count;
    if (n == 0u || (n == 1u && set->items[0].lo == 0x80u && set->items[0].hi == 0xFFFFu)) {
        free(set->items);
        return parser_add_mask_na(p, m, n == 0u ? RE_NA_NONE : RE_NA_ALL);
    }
    /* The search for an equal mask compares no ranges: a new mask gets a mode that no mask has. */
    const int32_t id = parser_add_mask_na(p, m, 0xFFu);
    if (id < 0) {
        free(set->items);
        return -1;
    }
    p->masks[id].non_ascii_mode = RE_NA_RANGES;
    p->masks[id].range_count = n;
    p->masks[id].ranges = set->items;
    return id;
}

/* The node for the non-ASCII code unit `cu` outside of a class, for a pattern without the flags u and v.
 * With the flag i, only the wide program can have a code unit that has an upper and a lower case. */
static int32_t parser_add_code_unit(ReParser *p, uint32_t cu) {
    const uint32_t canonical = (p->flags & CH_RE_FLAG_ICASE) != 0 ? re_canonicalize(cu) : cu;
    int is_single = canonical == cu;
    if ((p->flags & CH_RE_FLAG_ICASE) != 0) {
        ReRangeSet set = { NULL, 0u, 0u };
        ranges_add(p, &set, canonical, canonical);
        for (size_t i = 0; i < RE_CASE_RUN_COUNT; i++) {
            const uint32_t other = (uint32_t)((int32_t)canonical - re_case_runs[i].delta);
            if (other < re_case_runs[i].lo || other > re_case_runs[i].hi || re_canonicalize(other) != canonical) continue;
            ranges_add(p, &set, other, other);
            is_single = 0;
        }
        if (!is_single && p->wide && !p->failed) {
            ranges_normalize(&set);
            const uint64_t none[2] = { 0, 0 };
            const int32_t mid = parser_add_wide_mask(p, none, &set);
            const int32_t n = mid < 0 ? -1 : parser_alloc_node(p, NODE_CLASS);
            if (n >= 0) p->nodes[n].val = mid;
            return n;
        }
        free(set.items);
        if (!is_single) {
            p->has_non_ascii_fail = 1;
            return parser_alloc_node(p, NODE_FAIL);
        }
    }
    p->has_non_ascii_char = 1;
    const int32_t n = parser_alloc_node(p, NODE_CHAR);
    if (n >= 0) p->nodes[n].val = (int32_t)cu;
    return n;
}

static inline uint8_t na_mode_merge(uint8_t a, uint8_t b) {
    if (a == 4 || b == 4) return 4;
    if (a == 1 || b == 1) return 1;
    if (a == 0) return b;
    if (b == 0) return a;
    if (a == b) return a;
    return 1; /* 2 (\s) | 3 (\S) == 1 (all) */
}

static inline uint8_t na_mode_invert(uint8_t a) {
    switch (a) {
    case 0: return 1;
    case 1: return 0;
    case 2: return 3;
    case 3: return 2;
    default: return 4;
    }
}

/* Pre-scan to count capturing groups and reject unsupported features early. */
static int parser_prescan(ReParser *p) {
    int in_class = 0;
    int is_unicode = (p->flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS)) != 0;
    if (p->flags & CH_RE_FLAG_UNICODE_SETS) return 0; /* v-mode uses ICU */
    int32_t caps = 0;
    size_t i = 0;
    while (i < p->len) {
        uint8_t c = p->pat[i];
        if (c >= 0x80) {
            /* Non-ASCII pattern byte: unicode mode needs full ICU; non-unicode handled only if needed */
            if (is_unicode) return 0;
            /* Decline literal non-ASCII bytes in pattern to avoid UTF-8 vs UTF-16 ambiguity */
            return 0;
        }
        if (c == '\\') {
            i++;
            if (i >= p->len) return 0;
            uint8_t esc = p->pat[i++];
            if (esc == 'p' || esc == 'P') {
                if (!is_unicode || (p->flags & CH_RE_FLAG_ICASE) != 0 || i >= p->len || p->pat[i] != '{') return 0;
                size_t j = i + 1;
                while (j < p->len && p->pat[j] != '}') {
                    if (p->pat[j] >= 0x80) return 0;
                    j++;
                }
                if (j == i + 1 || j >= p->len || p->pat[j] != '}') return 0;
                i = j + 1;
                continue;
            }
            if (esc == 'k') {
                if (!in_class && i < p->len && p->pat[i] == '<') {
                    size_t j = i + 1;
                    while (j < p->len && p->pat[j] != '>') {
                        uint8_t nc = p->pat[j];
                        int ok = (nc >= 'A' && nc <= 'Z') || (nc >= 'a' && nc <= 'z') ||
                                 (nc >= '0' && nc <= '9') || nc == '_' || nc == '$';
                        if (!ok) return 0;
                        j++;
                    }
                    if (j == i + 1 || j >= p->len || p->pat[j] != '>') return 0;
                    i = j + 1;
                    continue;
                }
                return 0;
            }
            if (esc == 'u' && i < p->len && p->pat[i] == '{') return 0;
            continue;
        }
        if (in_class) {
            if (c == ']') in_class = 0;
            i++;
            continue;
        }
        if (c == '[') {
            in_class = 1;
            i++;
            continue;
        }
        if (c == '(') {
            if (i + 1 < p->len && p->pat[i + 1] == '?') {
                if (i + 2 >= p->len) return 0;
                uint8_t q = p->pat[i + 2];
                if (q == ':' || q == '=' || q == '!') {
                    i += 3;
                    continue;
                }
                if (q == '<') {
                    if (i + 3 >= p->len) return 0;
                    uint8_t q2 = p->pat[i + 3];
                    if (q2 == '=' || q2 == '!') {
                        /* Lookbehind (?<= or (?<! */
                        i += 4;
                        continue;
                    }
                    /* Named capturing group (?<name>...) with simple ASCII identifier name */
                    size_t name_start = i + 3;
                    size_t j = name_start;
                    while (j < p->len && p->pat[j] != '>') {
                        uint8_t nc = p->pat[j];
                        int ok = (nc >= 'A' && nc <= 'Z') || (nc >= 'a' && nc <= 'z') ||
                                 (nc >= '0' && nc <= '9') || nc == '_' || nc == '$';
                        if (!ok) return 0; /* non-ASCII or \u escape in name -> ICU */
                        j++;
                    }
                    if (j == name_start || j >= p->len || p->pat[j] != '>') return 0;
                    caps++;
                    if (caps >= CH_RE_MAX_CAPTURES) return 0;
                    p->cap_name_off[caps] = (uint32_t)name_start;
                    p->cap_name_len[caps] = (uint32_t)(j - name_start);
                    p->has_named_captures = 1;
                    i = j + 1;
                    continue;
                }
                if (q == 'i' || q == 'm' || q == 's' || q == '-') {
                    /* ES2025 modifier group (?ims-ims:...) */
                    size_t j = i + 2;
                    uint8_t seen_en = 0, seen_dis = 0;
                    int seen_dash = 0;
                    while (j < p->len && p->pat[j] != ':') {
                        uint8_t mc = p->pat[j++];
                        if (mc == '-') {
                            if (seen_dash) return 0;
                            seen_dash = 1;
                            continue;
                        }
                        uint8_t bit = 0;
                        if (mc == 'i') bit = CH_RE_FLAG_ICASE;
                        else if (mc == 'm') bit = CH_RE_FLAG_MULTILINE;
                        else if (mc == 's') bit = CH_RE_FLAG_DOTALL;
                        else return 0;
                        if ((seen_en | seen_dis) & bit) return 0;
                        if (seen_dash) seen_dis |= bit;
                        else seen_en |= bit;
                    }
                    if (j >= p->len || p->pat[j] != ':' || (seen_en | seen_dis) == 0) return 0;
                    i = j + 1;
                    continue;
                }
                return 0;
            }
            caps++;
            if (caps >= CH_RE_MAX_ALL_CAPTURES) return 0;
            i++;
            continue;
        }
        i++;
    }
    p->total_captures = caps;
    return 1;
}

/* Exact ASCII 128-bit mask for standard Unicode property escapes (\p{...} / \P{...}) in u-mode
 * without ignoreCase. Callers always tag the resulting mask with non_ascii_mode = 4 so non-ASCII
 * inputs fall back to ICU while ASCII strings run at native C / NEON SIMD speed. */
static int re_unicode_prop_ascii_mask(const uint8_t *name, size_t len, int negated, uint64_t out_mask[2]) {
    int gc_only = 0;
    if (len > 3 && name[0] == 'g' && name[1] == 'c' && name[2] == '=') {
        name += 3; len -= 3; gc_only = 1;
    } else if (len > 17 && memcmp(name, "General_Category=", 17) == 0) {
        name += 17; len -= 17; gc_only = 1;
    }
    uint64_t lo = 0ULL, hi = 0ULL;
    int matched = 1;
    if ((len == 1 && name[0] == 'L') || (len == 6 && memcmp(name, "Letter", 6) == 0) ||
        (len == 2 && name[0] == 'L' && name[1] == 'C') || (len == 12 && memcmp(name, "Cased_Letter", 12) == 0)) {
        lo = 0x0000000000000000ULL; hi = 0x07fffffe07fffffeULL;
    } else if ((len == 2 && name[0] == 'L' && name[1] == 'u') || (len == 16 && memcmp(name, "Uppercase_Letter", 16) == 0)) {
        lo = 0x0000000000000000ULL; hi = 0x0000000007fffffeULL;
    } else if ((len == 2 && name[0] == 'L' && name[1] == 'l') || (len == 16 && memcmp(name, "Lowercase_Letter", 16) == 0)) {
        lo = 0x0000000000000000ULL; hi = 0x07fffffe00000000ULL;
    } else if ((len == 2 && name[0] == 'L' && (name[1] == 't' || name[1] == 'm' || name[1] == 'o')) ||
               (len == 16 && memcmp(name, "Titlecase_Letter", 16) == 0) ||
               (len == 15 && memcmp(name, "Modifier_Letter", 15) == 0) ||
               (len == 12 && memcmp(name, "Other_Letter", 12) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 1 && name[0] == 'M') || (len == 4 && memcmp(name, "Mark", 4) == 0) ||
               (len == 2 && name[0] == 'M' && (name[1] == 'n' || name[1] == 'c' || name[1] == 'e')) ||
               (len == 15 && memcmp(name, "Nonspacing_Mark", 15) == 0) ||
               (len == 12 && memcmp(name, "Spacing_Mark", 12) == 0) ||
               (len == 14 && memcmp(name, "Enclosing_Mark", 14) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 1 && name[0] == 'N') || (len == 6 && memcmp(name, "Number", 6) == 0) ||
               (len == 2 && name[0] == 'N' && name[1] == 'd') || (len == 14 && memcmp(name, "Decimal_Number", 14) == 0)) {
        lo = 0x03ff000000000000ULL; hi = 0x0000000000000000ULL;
    } else if ((len == 2 && name[0] == 'N' && (name[1] == 'l' || name[1] == 'o')) ||
               (len == 13 && memcmp(name, "Letter_Number", 13) == 0) ||
               (len == 12 && memcmp(name, "Other_Number", 12) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 1 && name[0] == 'P') || (len == 11 && memcmp(name, "Punctuation", 11) == 0)) {
        lo = 0x8c00f7ee00000000ULL; hi = 0x28000000b8000001ULL;
    } else if ((len == 2 && name[0] == 'P' && name[1] == 'c') || (len == 21 && memcmp(name, "Connector_Punctuation", 21) == 0)) {
        lo = 0x0000000000000000ULL; hi = 0x0000000080000000ULL;
    } else if ((len == 2 && name[0] == 'P' && name[1] == 'd') || (len == 16 && memcmp(name, "Dash_Punctuation", 16) == 0)) {
        lo = 0x0000200000000000ULL; hi = 0x0000000000000000ULL;
    } else if ((len == 2 && name[0] == 'P' && name[1] == 's') || (len == 16 && memcmp(name, "Open_Punctuation", 16) == 0)) {
        lo = 0x0000010000000000ULL; hi = 0x0800000008000000ULL;
    } else if ((len == 2 && name[0] == 'P' && name[1] == 'e') || (len == 17 && memcmp(name, "Close_Punctuation", 17) == 0)) {
        lo = 0x0000020000000000ULL; hi = 0x2000000020000000ULL;
    } else if ((len == 2 && name[0] == 'P' && (name[1] == 'i' || name[1] == 'f')) ||
               (len == 19 && memcmp(name, "Initial_Punctuation", 19) == 0) ||
               (len == 17 && memcmp(name, "Final_Punctuation", 17) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 2 && name[0] == 'P' && name[1] == 'o') || (len == 17 && memcmp(name, "Other_Punctuation", 17) == 0)) {
        lo = 0x8c00d4ee00000000ULL; hi = 0x0000000010000001ULL;
    } else if ((len == 1 && name[0] == 'S') || (len == 6 && memcmp(name, "Symbol", 6) == 0)) {
        lo = 0x7000081000000000ULL; hi = 0x5000000140000000ULL;
    } else if ((len == 2 && name[0] == 'S' && name[1] == 'm') || (len == 11 && memcmp(name, "Math_Symbol", 11) == 0)) {
        lo = 0x7000080000000000ULL; hi = 0x5000000000000000ULL;
    } else if ((len == 2 && name[0] == 'S' && name[1] == 'c') || (len == 15 && memcmp(name, "Currency_Symbol", 15) == 0)) {
        lo = 0x0000001000000000ULL; hi = 0x0000000000000000ULL;
    } else if ((len == 2 && name[0] == 'S' && name[1] == 'k') || (len == 15 && memcmp(name, "Modifier_Symbol", 15) == 0)) {
        lo = 0x0000000000000000ULL; hi = 0x0000000140000000ULL;
    } else if ((len == 2 && name[0] == 'S' && name[1] == 'o') || (len == 12 && memcmp(name, "Other_Symbol", 12) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 1 && name[0] == 'Z') || (len == 9 && memcmp(name, "Separator", 9) == 0) ||
               (len == 2 && name[0] == 'Z' && name[1] == 's') || (len == 15 && memcmp(name, "Space_Separator", 15) == 0)) {
        lo = 0x0000000100000000ULL; hi = 0x0000000000000000ULL;
    } else if ((len == 2 && name[0] == 'Z' && (name[1] == 'l' || name[1] == 'p')) ||
               (len == 14 && memcmp(name, "Line_Separator", 14) == 0) ||
               (len == 19 && memcmp(name, "Paragraph_Separator", 19) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if ((len == 1 && name[0] == 'C') || (len == 5 && memcmp(name, "Other", 5) == 0) ||
               (len == 2 && name[0] == 'C' && name[1] == 'c') || (len == 7 && memcmp(name, "Control", 7) == 0)) {
        lo = 0x00000000ffffffffULL; hi = 0x8000000000000000ULL;
    } else if ((len == 2 && name[0] == 'C' && (name[1] == 'f' || name[1] == 's' || name[1] == 'o' || name[1] == 'n')) ||
               (len == 6 && memcmp(name, "Format", 6) == 0) ||
               (len == 9 && memcmp(name, "Surrogate", 9) == 0) ||
               (len == 11 && memcmp(name, "Private_Use", 11) == 0) ||
               (len == 10 && memcmp(name, "Unassigned", 10) == 0)) {
        lo = 0ULL; hi = 0ULL;
    } else if (!gc_only) {
        if (len == 5 && memcmp(name, "ASCII", 5) == 0) {
            lo = 0xffffffffffffffffULL; hi = 0xffffffffffffffffULL;
        } else if ((len == 15 && memcmp(name, "ASCII_Hex_Digit", 15) == 0) ||
                   (len == 4 && memcmp(name, "AHex", 4) == 0) ||
                   (len == 9 && memcmp(name, "Hex_Digit", 9) == 0) ||
                   (len == 3 && memcmp(name, "Hex", 3) == 0)) {
            lo = 0x03ff000000000000ULL; hi = 0x0000007e0000007eULL;
        } else if ((len == 11 && memcmp(name, "White_Space", 11) == 0) ||
                   (len == 6 && memcmp(name, "WSpace", 6) == 0) ||
                   (len == 5 && memcmp(name, "space", 5) == 0)) {
            lo = 0x0000000100003e00ULL; hi = 0x0000000000000000ULL;
        } else if ((len == 10 && memcmp(name, "Alphabetic", 10) == 0) ||
                   (len == 5 && memcmp(name, "Alpha", 5) == 0) ||
                   (len == 8 && memcmp(name, "ID_Start", 8) == 0) ||
                   (len == 3 && memcmp(name, "IDS", 3) == 0)) {
            lo = 0x0000000000000000ULL; hi = 0x07fffffe07fffffeULL;
        } else if ((len == 9 && memcmp(name, "Lowercase", 9) == 0) ||
                   (len == 5 && memcmp(name, "Lower", 5) == 0)) {
            lo = 0x0000000000000000ULL; hi = 0x07fffffe00000000ULL;
        } else if ((len == 9 && memcmp(name, "Uppercase", 9) == 0) ||
                   (len == 5 && memcmp(name, "Upper", 5) == 0)) {
            lo = 0x0000000000000000ULL; hi = 0x0000000007fffffeULL;
        } else if ((len == 11 && memcmp(name, "ID_Continue", 11) == 0) ||
                   (len == 3 && memcmp(name, "IDC", 3) == 0)) {
            lo = 0x03ff000000000000ULL; hi = 0x07fffffe87fffffeULL;
        } else {
            matched = 0;
        }
    } else {
        matched = 0;
    }
    if (!matched) return 0;
    if (negated) {
        lo = ~lo;
        hi = ~hi;
    }
    out_mask[0] = lo;
    out_mask[1] = hi;
    return 1;
}

/* Parse a single char or escape inside [...] (returns codepoint, or -2 for shorthand class). */
static int32_t parser_class_atom(ReParser *p, uint64_t out_mask[2], int *is_shorthand, uint8_t *out_na_mode) {
    *is_shorthand = 0;
    *out_na_mode = 0;
    if (p->pos >= p->len) { p->failed = 1; return -1; }
    uint8_t c = p->pat[p->pos++];
    if (c != '\\') return (int32_t)c;
    if (p->pos >= p->len) { p->failed = 1; return -1; }
    uint8_t esc = p->pat[p->pos++];
    int is_unicode = (p->flags & CH_RE_FLAG_UNICODE) != 0;
    switch (esc) {
    case 'd': *is_shorthand = 1; *out_na_mode = 0; mask_add_digit(out_mask); return -2;
    case 'D': { *is_shorthand = 1; *out_na_mode = 1; uint64_t t[2] = {0,0}; mask_add_digit(t); mask_invert(t); mask_or(out_mask, t); return -2; }
    case 'w': *is_shorthand = 1; *out_na_mode = 0; mask_add_word(out_mask); return -2;
    case 'W': { *is_shorthand = 1; *out_na_mode = 1; uint64_t t[2] = {0,0}; mask_add_word(t); mask_invert(t); mask_or(out_mask, t); return -2; }
    case 's': *is_shorthand = 1; *out_na_mode = 2; mask_add_space(out_mask); return -2;
    case 'S': { *is_shorthand = 1; *out_na_mode = 3; uint64_t t[2] = {0,0}; mask_add_space(t); mask_invert(t); mask_or(out_mask, t); return -2; }
    case 'p': case 'P': {
        if (!is_unicode || (p->flags & CH_RE_FLAG_ICASE) != 0 || p->pos >= p->len || p->pat[p->pos] != '{') {
            p->failed = 1;
            return -1;
        }
        p->pos++;
        size_t start = p->pos;
        while (p->pos < p->len && p->pat[p->pos] != '}') p->pos++;
        if (p->pos >= p->len || p->pat[p->pos] != '}') { p->failed = 1; return -1; }
        uint64_t t[2] = {0, 0};
        if (!re_unicode_prop_ascii_mask(p->pat + start, p->pos - start, esc == 'P', t)) {
            p->failed = 1;
            return -1;
        }
        p->pos++; /* consume '}' */
        *is_shorthand = 1;
        *out_na_mode = 4;
        mask_or(out_mask, t);
        return -2;
    }
    case 'b': return 0x08; /* backspace inside [...] */
    case 'f': return 0x0C;
    case 'n': return 0x0A;
    case 'r': return 0x0D;
    case 't': return 0x09;
    case 'v': return 0x0B;
    case '0':
        if (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
            p->failed = 1; /* legacy octal -> ICU */
            return -1;
        }
        return 0;
    case '1': case '2': case '3': case '4': case '5': case '6': case '7':
        p->failed = 1; /* legacy octal -> ICU */
        return -1;
    case 'c':
        if (p->pos < p->len) {
            uint8_t cc = p->pat[p->pos];
            if ((cc >= 'A' && cc <= 'Z') || (cc >= 'a' && cc <= 'z') ||
                (!is_unicode && ((cc >= '0' && cc <= '9') || cc == '_'))) {
                p->pos++;
                return (int32_t)(cc & 0x1Fu);
            }
        }
        p->failed = 1;
        return -1;
    case 'x':
        if (p->pos + 2 <= p->len) {
            int h0 = ch_re_hex_val(p->pat[p->pos]);
            int h1 = ch_re_hex_val(p->pat[p->pos + 1]);
            if (h0 >= 0 && h1 >= 0) {
                p->pos += 2;
                int32_t v = (h0 << 4) | h1;
                if (is_unicode && v >= 128) { p->failed = 1; return -1; }
                return v;
            }
        }
        if (is_unicode) { p->failed = 1; return -1; }
        return 'x';
    case 'u':
        if (p->pos + 4 <= p->len) {
            int h0 = ch_re_hex_val(p->pat[p->pos]);
            int h1 = ch_re_hex_val(p->pat[p->pos + 1]);
            int h2 = ch_re_hex_val(p->pat[p->pos + 2]);
            int h3 = ch_re_hex_val(p->pat[p->pos + 3]);
            if (h0 >= 0 && h1 >= 0 && h2 >= 0 && h3 >= 0) {
                p->pos += 4;
                int32_t v = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
                if (is_unicode && v >= 128) { p->failed = 1; return -1; }
                return v;
            }
        }
        if (is_unicode) { p->failed = 1; return -1; }
        return 'u';
    default:
        return (int32_t)esc;
    }
}

static int32_t parser_parse_class_items(ReParser *p, ReRangeSet *set) {
    int negated = 0;
    int icase = (p->flags & CH_RE_FLAG_ICASE) != 0;
    if (p->pos < p->len && p->pat[p->pos] == '^') {
        negated = 1;
        p->pos++;
    }
    uint64_t m[2] = {0, 0};
    uint8_t na_mode = 0;
    while (p->pos < p->len && p->pat[p->pos] != ']') {
        uint64_t sh[2] = {0, 0};
        int is_sh = 0;
        uint8_t sh_na = 0;
        int32_t a = parser_class_atom(p, sh, &is_sh, &sh_na);
        if (p->failed) return -1;
        if (is_sh) {
            mask_or(m, sh);
            na_mode = na_mode_merge(na_mode, sh_na);
            if (p->wide) ranges_add_mode(p, set, sh_na);
            if (p->pos + 1 < p->len && p->pat[p->pos] == '-' && p->pat[p->pos + 1] != ']') {
                /* Annex B [\d-z]: the class, a literal '-', and the next atom, which does not start a range
                 * ([\d-a-z] has no range). */
                p->pos++;
                mask_add_char(m, '-', 0);
                uint64_t sh2[2] = {0, 0};
                int is_sh2 = 0;
                uint8_t sh2_na = 0;
                const int32_t b = parser_class_atom(p, sh2, &is_sh2, &sh2_na);
                if (p->failed) return -1;
                if (is_sh2) {
                    mask_or(m, sh2);
                    na_mode = na_mode_merge(na_mode, sh2_na);
                    if (p->wide) ranges_add_mode(p, set, sh2_na);
                } else {
                    if (b >= 128) na_mode = RE_NA_COMPLEX;
                    mask_add_char(m, (uint32_t)b, icase);
                    if (p->wide) ranges_add(p, set, (uint32_t)b, (uint32_t)b);
                }
            }
            continue;
        }
        if (p->pos + 1 < p->len && p->pat[p->pos] == '-' && p->pat[p->pos + 1] != ']') {
            size_t dash_pos = p->pos;
            p->pos++; /* consume '-' */
            uint64_t sh2[2] = {0, 0};
            int is_sh2 = 0;
            uint8_t sh2_na = 0;
            int32_t b = parser_class_atom(p, sh2, &is_sh2, &sh2_na);
            if (p->failed) return -1;
            if (is_sh2) {
                /* Annex B [a-\d]: literal a, literal '-', plus shorthand */
                if (a >= 128) na_mode = RE_NA_COMPLEX;
                mask_add_char(m, (uint32_t)a, icase);
                mask_add_char(m, '-', 0);
                mask_or(m, sh2);
                na_mode = na_mode_merge(na_mode, sh2_na);
                if (p->wide) {
                    ranges_add(p, set, (uint32_t)a, (uint32_t)a);
                    ranges_add_mode(p, set, sh2_na);
                }
            } else {
                if (b < a) { p->failed = 1; return -1; }
                (void)dash_pos;
                if (a >= 128 || b >= 128) na_mode = RE_NA_COMPLEX;
                mask_add_range(m, (uint32_t)a, (uint32_t)b, icase);
                if (p->wide) ranges_add(p, set, (uint32_t)a, (uint32_t)b);
            }
        } else {
            if (a >= 128) na_mode = RE_NA_COMPLEX;
            mask_add_char(m, (uint32_t)a, icase);
            if (p->wide) ranges_add(p, set, (uint32_t)a, (uint32_t)a);
        }
    }
    if (p->pos >= p->len || p->pat[p->pos] != ']') {
        p->failed = 1;
        return -1;
    }
    p->pos++; /* consume ']' */
    if (p->wide) {
        ranges_normalize(set);
        if (p->failed) return -1;
        if (icase) ranges_close_over_case(p, set);
        if (p->failed) return -1;
        if (negated) {
            mask_invert(m);
            ranges_invert(p, set);
            if (p->failed) return -1;
        }
        if (mask_is_empty(m) && set->count == 0u) return parser_alloc_node(p, NODE_FAIL);
        const int32_t mid = parser_add_wide_mask(p, m, set);
        *set = (ReRangeSet){ NULL, 0u, 0u };
        if (mid < 0) return -1;
        const int32_t n = parser_alloc_node(p, NODE_CLASS);
        if (n >= 0) p->nodes[n].val = mid;
        return n;
    }
    if (negated) {
        mask_invert(m);
        na_mode = na_mode_invert(na_mode);
    }
    if (mask_is_empty(m)) {
        if (na_mode != 0) p->has_non_ascii_fail = 1;
        return parser_alloc_node(p, NODE_FAIL);
    }
    int32_t mid = parser_add_mask_na(p, m, na_mode);
    if (mid < 0) return -1;
    int32_t n = parser_alloc_node(p, NODE_CLASS);
    if (n >= 0) p->nodes[n].val = mid;
    return n;
}

static int32_t parser_parse_class(ReParser *p) {
    ReRangeSet set = { NULL, 0u, 0u };
    const int32_t n = parser_parse_class_items(p, &set);
    free(set.items);
    return n;
}

static int32_t parser_parse_alt(ReParser *p, int depth);

static int parser_try_brace_quant(ReParser *p, uint32_t *out_min, uint32_t *out_max) {
    size_t save = p->pos;
    if (p->pos >= p->len || p->pat[p->pos] != '{') return 0;
    p->pos++;
    if (p->pos >= p->len || p->pat[p->pos] < '0' || p->pat[p->pos] > '9') {
        p->pos = save;
        return 0;
    }
    uint64_t lo = 0;
    while (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
        lo = lo * 10u + (uint64_t)(p->pat[p->pos++] - '0');
        if (lo > 1000000u) lo = 1000000u;
    }
    if (p->pos < p->len && p->pat[p->pos] == '}') {
        p->pos++;
        *out_min = (uint32_t)lo;
        *out_max = (uint32_t)lo;
        return 1;
    }
    if (p->pos < p->len && p->pat[p->pos] == ',') {
        p->pos++;
        if (p->pos < p->len && p->pat[p->pos] == '}') {
            p->pos++;
            *out_min = (uint32_t)lo;
            *out_max = CH_RE_INF;
            return 1;
        }
        if (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
            uint64_t hi = 0;
            while (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
                hi = hi * 10u + (uint64_t)(p->pat[p->pos++] - '0');
                if (hi > 1000000u) hi = 1000000u;
            }
            if (p->pos < p->len && p->pat[p->pos] == '}') {
                p->pos++;
                if (hi < lo) { p->failed = 1; return 0; }
                *out_min = (uint32_t)lo;
                *out_max = (uint32_t)hi;
                return 1;
            }
        }
    }
    p->pos = save;
    return 0;
}

static int32_t parser_parse_atom(ReParser *p, int depth, int *quantifiable) {
    *quantifiable = 1;
    if (p->failed || p->pos >= p->len) return -1;
    uint8_t c = p->pat[p->pos++];
    int is_unicode = (p->flags & CH_RE_FLAG_UNICODE) != 0;

    switch (c) {
    case '^':
        *quantifiable = 0;
        return parser_alloc_node(p, NODE_BOL);
    case '$':
        *quantifiable = 0;
        return parser_alloc_node(p, NODE_EOL);
    case '.':
        return parser_alloc_node(p, NODE_DOT);
    case '[':
        return parser_parse_class(p);
    case '(': {
        if (depth > 512) { p->failed = 1; return -1; }
        if (p->pos < p->len && p->pat[p->pos] == '?') {
            p->pos++;
            if (p->pos >= p->len) { p->failed = 1; return -1; }
            uint8_t q = p->pat[p->pos++];
            if (q == ':') {
                int32_t inner = parser_parse_alt(p, depth + 1);
                if (p->failed || p->pos >= p->len || p->pat[p->pos] != ')') { p->failed = 1; return -1; }
                p->pos++;
                return inner;
            } else if (q == '=' || q == '!') {
                int32_t inner = parser_parse_alt(p, depth + 1);
                if (p->failed || p->pos >= p->len || p->pat[p->pos] != ')') { p->failed = 1; return -1; }
                p->pos++;
                int32_t la = parser_alloc_node(p, NODE_LOOKAHEAD);
                if (la >= 0) {
                    p->nodes[la].child = inner;
                    p->nodes[la].val = (q == '=') ? 1 : 0;
                }
                *quantifiable = 0; /* parser_parse_seq has the rule for a quantifier here */
                return la;
            } else if (q == '<') {
                if (p->pos < p->len && (p->pat[p->pos] == '=' || p->pat[p->pos] == '!')) {
                    uint8_t lbq = p->pat[p->pos++];
                    p->has_lookbehind = 1;
                    int32_t inner = parser_parse_alt(p, depth + 1);
                    if (p->failed || p->pos >= p->len || p->pat[p->pos] != ')') { p->failed = 1; return -1; }
                    p->pos++;
                    int32_t lb = parser_alloc_node(p, NODE_LOOKBEHIND);
                    if (lb >= 0) {
                        p->nodes[lb].child = inner;
                        p->nodes[lb].val = (lbq == '=') ? 1 : 0;
                    }
                    *quantifiable = 0;
                    return lb;
                }
                /* Named capturing group (?<name>...) validated during prescan */
                while (p->pos < p->len && p->pat[p->pos] != '>') p->pos++;
                if (p->pos >= p->len || p->pat[p->pos] != '>') { p->failed = 1; return -1; }
                p->pos++; /* consume '>' */
                /* Fall through to normal capture creation */
            } else if (q == 'i' || q == 'm' || q == 's' || q == '-') {
                /* ES2025 modifier group (?ims-ims:...) */
                uint8_t en = 0, dis = 0;
                int seen_dash = 0;
                p->pos--; /* re-read q */
                while (p->pos < p->len && p->pat[p->pos] != ':') {
                    uint8_t mc = p->pat[p->pos++];
                    if (mc == '-') {
                        if (seen_dash) { p->failed = 1; return -1; }
                        seen_dash = 1;
                        continue;
                    }
                    uint8_t bit = 0;
                    if (mc == 'i') bit = CH_RE_FLAG_ICASE;
                    else if (mc == 'm') bit = CH_RE_FLAG_MULTILINE;
                    else if (mc == 's') bit = CH_RE_FLAG_DOTALL;
                    else { p->failed = 1; return -1; }
                    if ((en | dis) & bit) { p->failed = 1; return -1; }
                    if (seen_dash) dis |= bit;
                    else en |= bit;
                }
                if (p->pos >= p->len || p->pat[p->pos] != ':' || (en | dis) == 0) {
                    p->failed = 1;
                    return -1;
                }
                p->pos++; /* consume ':' */
                uint8_t saved_flags = p->flags;
                p->flags = (uint8_t)((saved_flags | en) & ~dis);
                p->has_modifiers = 1;
                int32_t inner = parser_parse_alt(p, depth + 1);
                p->flags = saved_flags;
                if (p->failed || p->pos >= p->len || p->pat[p->pos] != ')') { p->failed = 1; return -1; }
                p->pos++;
                return inner;
            } else {
                p->failed = 1;
                return -1;
            }
        }
        int32_t cap_id = ++p->cur_capture;
        int32_t inner = parser_parse_alt(p, depth + 1);
        if (p->failed || p->pos >= p->len || p->pat[p->pos] != ')') { p->failed = 1; return -1; }
        p->pos++;
        int32_t cap = parser_alloc_node(p, NODE_CAPTURE);
        if (cap >= 0) {
            p->nodes[cap].val = cap_id;
            p->nodes[cap].child = inner;
        }
        return cap;
    }
    case '\\': {
        if (p->pos >= p->len) { p->failed = 1; return -1; }
        uint8_t esc = p->pat[p->pos++];
        switch (esc) {
        case 'b': *quantifiable = 0; return parser_alloc_node(p, NODE_WB);
        case 'B': *quantifiable = 0; return parser_alloc_node(p, NODE_NWB);
        case 'd': { uint64_t m[2]={0,0}; mask_add_digit(m); int32_t mid=parser_add_mask_na(p,m,0); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 'D': { uint64_t m[2]={0,0}; mask_add_digit(m); mask_invert(m); int32_t mid=parser_add_mask_na(p,m,1); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 'w': { uint64_t m[2]={0,0}; mask_add_word(m); int32_t mid=parser_add_mask_na(p,m,0); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 'W': { uint64_t m[2]={0,0}; mask_add_word(m); mask_invert(m); int32_t mid=parser_add_mask_na(p,m,1); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 's': { uint64_t m[2]={0,0}; mask_add_space(m); int32_t mid=parser_add_mask_na(p,m,2); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 'S': { uint64_t m[2]={0,0}; mask_add_space(m); mask_invert(m); int32_t mid=parser_add_mask_na(p,m,3); int32_t n=parser_alloc_node(p,NODE_CLASS); if(n>=0) p->nodes[n].val=mid; return n; }
        case 'p': case 'P': {
            if (!is_unicode || (p->flags & CH_RE_FLAG_ICASE) != 0 || p->pos >= p->len || p->pat[p->pos] != '{') {
                p->failed = 1;
                return -1;
            }
            p->pos++;
            size_t start = p->pos;
            while (p->pos < p->len && p->pat[p->pos] != '}') p->pos++;
            if (p->pos >= p->len || p->pat[p->pos] != '}') { p->failed = 1; return -1; }
            uint64_t m[2] = {0, 0};
            if (!re_unicode_prop_ascii_mask(p->pat + start, p->pos - start, esc == 'P', m)) {
                p->failed = 1;
                return -1;
            }
            p->pos++; /* consume '}' */
            if (mask_is_empty(m)) {
                p->has_non_ascii_fail = 1;
                return parser_alloc_node(p, NODE_FAIL);
            }
            int32_t mid = parser_add_mask_na(p, m, 4);
            if (mid < 0) return -1;
            int32_t n = parser_alloc_node(p, NODE_CLASS);
            if (n >= 0) p->nodes[n].val = mid;
            return n;
        }
        case 'f': { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0x0C; return n; }
        case 'n': { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0x0A; return n; }
        case 'r': { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0x0D; return n; }
        case 't': { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0x09; return n; }
        case 'v': { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0x0B; return n; }
        case '0':
            if (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
                p->failed = 1;
                return -1;
            }
            { int32_t n=parser_alloc_node(p,NODE_CHAR); if(n>=0) p->nodes[n].val=0; return n; }
        case '1': case '2': case '3': case '4': case '5': case '6': case '7': case '8': case '9': {
            uint32_t num = (uint32_t)(esc - '0');
            while (p->pos < p->len && p->pat[p->pos] >= '0' && p->pat[p->pos] <= '9') {
                num = num * 10u + (uint32_t)(p->pat[p->pos++] - '0');
                if (num > 1000u) break;
            }
            if ((int32_t)num <= p->total_captures && num >= 1) {
                int32_t n = parser_alloc_node(p, NODE_BACKREF);
                if (n >= 0) {
                    p->nodes[n].val = (int32_t)num;
                    p->nodes[n].greedy = 0; /* single capture index */
                }
                return n;
            }
            /* Annex B legacy octal / decimal escape -> decline to ICU */
            p->failed = 1;
            return -1;
        }
        case 'k':
            if (p->has_named_captures && p->pos < p->len && p->pat[p->pos] == '<') {
                p->pos++;
                size_t name_start = p->pos;
                while (p->pos < p->len && p->pat[p->pos] != '>') p->pos++;
                if (p->pos >= p->len || p->pat[p->pos] != '>') { p->failed = 1; return -1; }
                size_t name_len = p->pos - name_start;
                p->pos++; /* consume '>' */
                uint32_t mask = 0;
                for (int32_t g = 1; g <= p->total_captures && g < CH_RE_MAX_CAPTURES; g++) {
                    if (p->cap_name_len[g] == (uint32_t)name_len &&
                        memcmp(p->pat + p->cap_name_off[g], p->pat + name_start, name_len) == 0) {
                        mask |= (1u << (uint32_t)g);
                    }
                }
                if (mask == 0) { p->failed = 1; return -1; }
                int32_t n = parser_alloc_node(p, NODE_BACKREF);
                if (n >= 0) {
                    p->nodes[n].val = (int32_t)mask;
                    p->nodes[n].greedy = 1; /* bitmask of named capture groups */
                }
                return n;
            }
            if (is_unicode || p->has_named_captures) { p->failed = 1; return -1; }
            { int32_t n = parser_alloc_node(p, NODE_CHAR); if (n >= 0) p->nodes[n].val = 'k'; return n; }
        case 'c':
            if (p->pos < p->len) {
                uint8_t cc = p->pat[p->pos];
                if ((cc >= 'A' && cc <= 'Z') || (cc >= 'a' && cc <= 'z')) {
                    p->pos++;
                    int32_t n = parser_alloc_node(p, NODE_CHAR);
                    if (n >= 0) p->nodes[n].val = (int32_t)(cc & 0x1Fu);
                    return n;
                }
            }
            p->failed = 1;
            return -1;
        case 'x':
            if (p->pos + 2 <= p->len) {
                int h0 = ch_re_hex_val(p->pat[p->pos]);
                int h1 = ch_re_hex_val(p->pat[p->pos + 1]);
                if (h0 >= 0 && h1 >= 0) {
                    p->pos += 2;
                    int32_t v = (h0 << 4) | h1;
                    if (v >= 128) {
                        if (is_unicode) { p->failed = 1; return -1; }
                        return parser_add_code_unit(p, (uint32_t)v);
                    }
                    int32_t n = parser_alloc_node(p, NODE_CHAR);
                    if (n >= 0) p->nodes[n].val = v;
                    return n;
                }
            }
            if (is_unicode) { p->failed = 1; return -1; }
            { int32_t n = parser_alloc_node(p, NODE_CHAR); if (n >= 0) p->nodes[n].val = 'x'; return n; }
        case 'u':
            if (p->pos + 4 <= p->len) {
                int h0 = ch_re_hex_val(p->pat[p->pos]);
                int h1 = ch_re_hex_val(p->pat[p->pos + 1]);
                int h2 = ch_re_hex_val(p->pat[p->pos + 2]);
                int h3 = ch_re_hex_val(p->pat[p->pos + 3]);
                if (h0 >= 0 && h1 >= 0 && h2 >= 0 && h3 >= 0) {
                    p->pos += 4;
                    int32_t v = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
                    if (v >= 128) {
                        if (is_unicode) { p->failed = 1; return -1; }
                        return parser_add_code_unit(p, (uint32_t)v);
                    }
                    int32_t n = parser_alloc_node(p, NODE_CHAR);
                    if (n >= 0) p->nodes[n].val = v;
                    return n;
                }
            }
            if (is_unicode) { p->failed = 1; return -1; }
            { int32_t n = parser_alloc_node(p, NODE_CHAR); if (n >= 0) p->nodes[n].val = 'u'; return n; }
        default: {
            int32_t n = parser_alloc_node(p, NODE_CHAR);
            if (n >= 0) p->nodes[n].val = (int32_t)esc;
            return n;
        }
        }
    }
    default: {
        int32_t n = parser_alloc_node(p, NODE_CHAR);
        if (n >= 0) p->nodes[n].val = (int32_t)c;
        return n;
    }
    }
}

static int32_t parser_parse_seq(ReParser *p, int depth) {
    int32_t head = -1, tail = -1;
    int count = 0;
    while (!p->failed && p->pos < p->len) {
        uint8_t c = p->pat[p->pos];
        if (c == '|' || c == ')') break;
        int quantifiable = 1;
        int32_t item = parser_parse_atom(p, depth, &quantifiable);
        if (p->failed || item < 0) return -1;

        /* Check optional quantifier */
        if (p->pos < p->len) {
            uint8_t q = p->pat[p->pos];
            uint32_t qmin = 0, qmax = 0;
            int has_q = 0;
            if (q == '*') { p->pos++; qmin = 0; qmax = CH_RE_INF; has_q = 1; }
            else if (q == '+') { p->pos++; qmin = 1; qmax = CH_RE_INF; has_q = 1; }
            else if (q == '?') { p->pos++; qmin = 0; qmax = 1; has_q = 1; }
            else if (q == '{') { has_q = parser_try_brace_quant(p, &qmin, &qmax); }
            if (p->failed) return -1;
            if (has_q) {
                /* Annex B permits a quantifier after a lookahead without the flags u and v. */
                const int lookahead = !quantifiable && p->nodes[item].kind == NODE_LOOKAHEAD &&
                    (p->flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS)) == 0;
                if (!quantifiable && !lookahead) {
                    p->failed = 1;
                    return -1;
                }
                uint8_t greedy = 1;
                if (p->pos < p->len && p->pat[p->pos] == '?') {
                    p->pos++;
                    greedy = 0;
                }
                if (lookahead) {
                    /* An optional iteration that matches no characters fails (RepeatMatcher), so only the
                     * required iterations count, and all of them give the same result. */
                    if (qmin == 0) item = parser_alloc_node(p, NODE_EMPTY);
                } else if (qmin == 0 && qmax == 0) {
                    item = parser_alloc_node(p, NODE_EMPTY);
                } else if (!(qmin == 1 && qmax == 1)) {
                    int32_t qn = parser_alloc_node(p, NODE_QUANT);
                    if (qn < 0) return -1;
                    p->nodes[qn].child = item;
                    p->nodes[qn].min_rep = qmin;
                    p->nodes[qn].max_rep = qmax;
                    p->nodes[qn].greedy = greedy;
                    item = qn;
                }
            }
        }
        if (head < 0) { head = tail = item; }
        else { p->nodes[tail].next = item; tail = item; }
        count++;
    }
    if (p->failed) return -1;
    if (count == 0) return parser_alloc_node(p, NODE_EMPTY);
    if (count == 1) return head;
    int32_t seq = parser_alloc_node(p, NODE_SEQ);
    if (seq >= 0) p->nodes[seq].child = head;
    return seq;
}

static int32_t parser_parse_alt(ReParser *p, int depth) {
    int32_t first = parser_parse_seq(p, depth);
    if (p->failed) return -1;
    if (p->pos >= p->len || p->pat[p->pos] != '|') return first;
    int32_t head = first, tail = first;
    while (!p->failed && p->pos < p->len && p->pat[p->pos] == '|') {
        p->pos++; /* consume '|' */
        int32_t br = parser_parse_seq(p, depth);
        if (p->failed) return -1;
        p->nodes[tail].next = br;
        tail = br;
    }
    int32_t alt = parser_alloc_node(p, NODE_ALT);
    if (alt >= 0) p->nodes[alt].child = head;
    return alt;
}

/* ============================================================================
 * AST Static Analysis (capture spans, emptyability, first_mask, anchors)
 * ============================================================================ */

static void ast_analyze(ReParser *p, int32_t id) {
    ReNode *n = &p->nodes[id];
    n->cap_lo = 0;
    n->cap_hi = 0;
    switch (n->kind) {
    case NODE_EMPTY:
    case NODE_BOL:
    case NODE_EOL:
    case NODE_WB:
    case NODE_NWB:
    case NODE_BACKREF:
        n->can_empty = 1;
        return;
    case NODE_FAIL:
    case NODE_CHAR:
    case NODE_DOT:
    case NODE_CLASS:
        n->can_empty = 0;
        return;
    case NODE_CAPTURE:
        ast_analyze(p, n->child);
        n->can_empty = p->nodes[n->child].can_empty;
        n->cap_lo = n->val;
        n->cap_hi = n->val;
        if (p->nodes[n->child].cap_hi > n->cap_hi) n->cap_hi = p->nodes[n->child].cap_hi;
        return;
    case NODE_LOOKAHEAD:
    case NODE_LOOKBEHIND:
        ast_analyze(p, n->child);
        n->can_empty = 1;
        n->cap_lo = p->nodes[n->child].cap_lo;
        n->cap_hi = p->nodes[n->child].cap_hi;
        return;
    case NODE_QUANT:
        ast_analyze(p, n->child);
        n->can_empty = (n->min_rep == 0) || p->nodes[n->child].can_empty;
        n->cap_lo = p->nodes[n->child].cap_lo;
        n->cap_hi = p->nodes[n->child].cap_hi;
        return;
    case NODE_SEQ: {
        uint8_t all_empty = 1;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            ast_analyze(p, c);
            if (!p->nodes[c].can_empty) all_empty = 0;
            if (p->nodes[c].cap_lo > 0) {
                if (n->cap_lo == 0 || p->nodes[c].cap_lo < n->cap_lo) n->cap_lo = p->nodes[c].cap_lo;
                if (p->nodes[c].cap_hi > n->cap_hi) n->cap_hi = p->nodes[c].cap_hi;
            }
        }
        n->can_empty = all_empty;
        return;
    }
    case NODE_ALT: {
        uint8_t any_empty = 0;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            ast_analyze(p, c);
            if (p->nodes[c].can_empty) any_empty = 1;
            if (p->nodes[c].cap_lo > 0) {
                if (n->cap_lo == 0 || p->nodes[c].cap_lo < n->cap_lo) n->cap_lo = p->nodes[c].cap_lo;
                if (p->nodes[c].cap_hi > n->cap_hi) n->cap_hi = p->nodes[c].cap_hi;
            }
        }
        n->can_empty = any_empty;
        return;
    }
    }
}

/* Compute set of possible first ASCII bytes of any non-empty match.
 * Returns 1 if node can match without consuming any byte before exiting (so caller
 * must continue to next sibling in a sequence). */
static int ast_first_mask(const ReParser *p, int32_t id, uint64_t out[2]) {
    const ReNode *n = &p->nodes[id];
    switch (n->kind) {
    case NODE_EMPTY:
    case NODE_BOL:
    case NODE_EOL:
    case NODE_WB:
    case NODE_NWB:
        return 1;
    case NODE_FAIL:
        return 0;
    case NODE_BACKREF:
        mask_set_all(out);
        return 1;
    case NODE_CHAR:
        mask_add_char(out, (uint32_t)n->val, (n->flags & CH_RE_FLAG_ICASE) != 0);
        return 0;
    case NODE_DOT:
        mask_add_dot(out, (n->flags & CH_RE_FLAG_DOTALL) != 0);
        return 0;
    case NODE_CLASS: {
        const ReMask *rm = &p->masks[n->val];
        /* One ASCII character and non-ASCII characters: no filter for the first byte. */
        if (rm->non_ascii_mode != 0 && mask_single_byte(rm->m) >= 0) mask_set_all(out);
        else mask_or(out, rm->m);
        return 0;
    }
    case NODE_CAPTURE:
        return ast_first_mask(p, n->child, out);
    case NODE_LOOKAHEAD:
    case NODE_LOOKBEHIND:
        /* Lookaround consumes nothing; conservative pass-through */
        return 1;
    case NODE_QUANT:
        (void)ast_first_mask(p, n->child, out);
        return n->can_empty ? 1 : 0;
    case NODE_SEQ: {
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            int ce = ast_first_mask(p, c, out);
            if (!ce) return 0;
        }
        return 1;
    }
    case NODE_ALT: {
        int any_ce = 0;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (ast_first_mask(p, c, out)) any_ce = 1;
        }
        return any_ce;
    }
    }
    mask_set_all(out);
    return 1;
}

static int ast_starts_with_bol(const ReParser *p, int32_t id) {
    const ReNode *n = &p->nodes[id];
    switch (n->kind) {
    case NODE_BOL: return 1;
    case NODE_CAPTURE: return ast_starts_with_bol(p, n->child);
    case NODE_SEQ:
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (p->nodes[c].kind == NODE_EMPTY) continue;
            return ast_starts_with_bol(p, c);
        }
        return 0;
    case NODE_ALT:
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (!ast_starts_with_bol(p, c)) return 0;
        }
        return n->child >= 0;
    default:
        return 0;
    }
}

static int ast_never_matches(const ReParser *p, int32_t id) {
    const ReNode *n = &p->nodes[id];
    switch (n->kind) {
    case NODE_FAIL: return 1;
    case NODE_CAPTURE: return ast_never_matches(p, n->child);
    case NODE_QUANT: return n->min_rep > 0 && ast_never_matches(p, n->child);
    case NODE_SEQ:
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (ast_never_matches(p, c)) return 1;
        }
        return 0;
    case NODE_ALT:
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (!ast_never_matches(p, c)) return 0;
        }
        return n->child >= 0;
    default:
        return 0;
    }
}

/* Extract longest required literal substring from a top-level sequence (must occur in every match). */
static void ast_extract_req_lit(
    const ReParser *p,
    int32_t root,
    uint8_t out_lit[32],
    uint8_t *out_len,
    uint8_t *out_is_prefix
) {
    *out_len = 0;
    *out_is_prefix = 0;
    /* Unwrap outer capture if single */
    int32_t cur = root;
    while (cur >= 0 && p->nodes[cur].kind == NODE_CAPTURE) cur = p->nodes[cur].child;
    if (cur < 0) return;

    if (p->nodes[cur].kind == NODE_CHAR) {
        if (p->nodes[cur].val >= 128) return;
        out_lit[0] = (uint8_t)p->nodes[cur].val;
        *out_len = 1;
        *out_is_prefix = 1;
        return;
    }
    if (p->nodes[cur].kind != NODE_SEQ) return;

    uint8_t best[32];
    uint8_t best_len = 0;
    uint8_t best_prefix = 0;

    uint8_t run[32];
    uint8_t run_len = 0;
    uint8_t run_is_prefix = 1;
    int seen_consuming = 0;

    for (int32_t c = p->nodes[cur].child; c >= 0; c = p->nodes[c].next) {
        int32_t u = c;
        while (u >= 0 && p->nodes[u].kind == NODE_CAPTURE) u = p->nodes[u].child;
        ReNodeKind k = p->nodes[u].kind;
        if (k == NODE_CHAR && p->nodes[u].val < 128) {
            if (run_len == 0) run_is_prefix = !seen_consuming;
            if (run_len < 32) run[run_len++] = (uint8_t)p->nodes[u].val;
            seen_consuming = 1;
        } else if (k == NODE_EMPTY || k == NODE_BOL || k == NODE_WB || k == NODE_NWB ||
                   k == NODE_LOOKAHEAD || k == NODE_LOOKBEHIND) {
            /* Zero-width boundary: terminates current contiguous literal run */
            if (run_len > best_len || (run_len == best_len && run_is_prefix && !best_prefix)) {
                memcpy(best, run, run_len);
                best_len = run_len;
                best_prefix = run_is_prefix;
            }
            run_len = 0;
        } else {
            if (run_len > best_len || (run_len == best_len && run_is_prefix && !best_prefix)) {
                memcpy(best, run, run_len);
                best_len = run_len;
                best_prefix = run_is_prefix;
            }
            run_len = 0;
            seen_consuming = 1;
        }
    }
    if (run_len > best_len || (run_len == best_len && run_is_prefix && !best_prefix)) {
        memcpy(best, run, run_len);
        best_len = run_len;
        best_prefix = run_is_prefix;
    }
    if (best_len > 0) {
        memcpy(out_lit, best, best_len);
        *out_len = best_len;
        *out_is_prefix = best_prefix;
    }
}

/* ============================================================================
 * Bounded 64-State Pre-Compiled ASCII DFA (Tier 1)
 * ============================================================================ */

typedef struct {
    uint64_t accept[4];
    uint64_t accept_eof[4];
    uint64_t first_mask[2];
    uint8_t num_states;
    uint8_t anchored_start;
    uint8_t exact_end;
    uint8_t has_non_empty_accept;
    uint8_t ascii_only; /* no character of a match is non-ASCII: the DFA also runs on WTF-8 bytes */
    uint8_t pad_[3];
    uint8_t trans[][128];
} ChRegexDfa;

static inline int dfa_bit_test(const uint64_t bits[4], uint8_t s) {
    return (int)((bits[s >> 6] >> (s & 63u)) & 1u);
}

static inline void dfa_bit_set(uint64_t bits[4], uint8_t s) {
    bits[s >> 6] |= ((uint64_t)1u << (s & 63u));
}

typedef struct {
    uint64_t lo;
    uint64_t hi;
} DfaSet;

static inline DfaSet dfa_set_bit(int32_t bit) {
    DfaSet r = {0, 0};
    if (bit < 64) r.lo = (uint64_t)1u << (unsigned)bit;
    else r.hi = (uint64_t)1u << (unsigned)(bit - 64);
    return r;
}

static inline int dfa_set_has(DfaSet s, int32_t bit) {
    if (bit < 64) return (int)((s.lo >> (unsigned)bit) & 1u);
    return (int)((s.hi >> (unsigned)(bit - 64)) & 1u);
}

static inline int dfa_set_eq(DfaSet a, DfaSet b) {
    return a.lo == b.lo && a.hi == b.hi;
}

static inline int dfa_set_empty(DfaSet s) {
    return (s.lo | s.hi) == 0;
}

typedef enum {
    NFA_MATCH = 0,
    NFA_END_ANCHOR,
    NFA_EPS,
    NFA_EPS2,
    NFA_MASK,
} NfaKind;

typedef struct {
    NfaKind kind;
    int32_t out1;
    int32_t out2;
    uint64_t mask[2];
} NfaNode;

typedef struct {
    NfaNode nodes[CH_RE_DFA_MAX_NFA];
    int32_t count;
    int ok;
    int has_alt;
    int has_bol;
    int has_eol;
    int has_non_ascii;
} DfaBuilder;

static int32_t dfa_add_node(DfaBuilder *b, NfaKind k, int32_t o1, int32_t o2) {
    if (!b->ok || b->count >= CH_RE_DFA_MAX_NFA) { b->ok = 0; return -1; }
    int32_t id = b->count++;
    b->nodes[id].kind = k;
    b->nodes[id].out1 = o1;
    b->nodes[id].out2 = o2;
    b->nodes[id].mask[0] = 0;
    b->nodes[id].mask[1] = 0;
    return id;
}

static int32_t dfa_lower(DfaBuilder *b, const ReParser *p, int32_t id, int32_t next_id, int at_start) {
    if (!b->ok) return -1;
    const ReNode *n = &p->nodes[id];
    int icase = (p->flags & CH_RE_FLAG_ICASE) != 0;
    int dotall = (p->flags & CH_RE_FLAG_DOTALL) != 0;
    int multiline = (p->flags & CH_RE_FLAG_MULTILINE) != 0;

    switch (n->kind) {
    case NODE_EMPTY:
        return next_id;
    case NODE_FAIL:
        b->ok = 0;
        return -1;
    case NODE_BOL:
        if (multiline || !at_start) { b->ok = 0; return -1; }
        b->has_bol = 1;
        return next_id;
    case NODE_EOL:
        if (multiline) { b->ok = 0; return -1; }
        b->has_eol = 1;
        return dfa_add_node(b, NFA_END_ANCHOR, next_id, -1);
    case NODE_WB:
    case NODE_NWB:
    case NODE_BACKREF:
    case NODE_LOOKAHEAD:
    case NODE_LOOKBEHIND:
        b->ok = 0;
        return -1;
    case NODE_CHAR: {
        if (n->val >= 128) { b->ok = 0; return -1; }
        int32_t nid = dfa_add_node(b, NFA_MASK, next_id, -1);
        if (nid >= 0) mask_add_char(b->nodes[nid].mask, (uint32_t)n->val, icase);
        return nid;
    }
    case NODE_DOT: {
        int32_t nid = dfa_add_node(b, NFA_MASK, next_id, -1);
        if (nid >= 0) mask_add_dot(b->nodes[nid].mask, dotall);
        b->has_non_ascii = 1;
        return nid;
    }
    case NODE_CLASS: {
        int32_t nid = dfa_add_node(b, NFA_MASK, next_id, -1);
        if (nid >= 0) {
            b->nodes[nid].mask[0] = p->masks[n->val].m[0];
            b->nodes[nid].mask[1] = p->masks[n->val].m[1];
        }
        if (p->masks[n->val].non_ascii_mode != 0) b->has_non_ascii = 1;
        return nid;
    }
    case NODE_CAPTURE:
        return dfa_lower(b, p, n->child, next_id, at_start);
    case NODE_SEQ: {
        int32_t items[128];
        int cnt = 0;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (cnt >= 128) { b->ok = 0; return -1; }
            items[cnt++] = c;
        }
        int32_t cur_next = next_id;
        for (int i = cnt - 1; i >= 0; i--) {
            cur_next = dfa_lower(b, p, items[i], cur_next, at_start && i == 0);
            if (!b->ok) return -1;
        }
        return cur_next;
    }
    case NODE_ALT: {
        b->has_alt = 1;
        int32_t branches[64];
        int cnt = 0;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (cnt >= 64) { b->ok = 0; return -1; }
            branches[cnt++] = dfa_lower(b, p, c, next_id, at_start);
            if (!b->ok) return -1;
        }
        if (cnt == 0) return next_id;
        int32_t cur = branches[cnt - 1];
        for (int i = cnt - 2; i >= 0; i--) {
            cur = dfa_add_node(b, NFA_EPS2, branches[i], cur);
            if (!b->ok) return -1;
        }
        return cur;
    }
    case NODE_QUANT: {
        if (!n->greedy || n->min_rep > 8 || (n->max_rep != CH_RE_INF && n->max_rep > 16)) {
            b->ok = 0;
            return -1;
        }
        /* A variable-count quantifier introduces a backtracking choice (e.g. /(?:a)?(?:ab)?/ on "ab"
         * matches "a" in ECMA-262, not the longest match "ab"), so exact_end requires prefix-free or EOF-only. */
        if (n->min_rep != n->max_rep) b->has_alt = 1;
        int32_t cur_next = next_id;
        if (n->max_rep == CH_RE_INF) {
            /* Optional loop */
            int32_t split = dfa_add_node(b, NFA_EPS2, -1, cur_next);
            if (!b->ok) return -1;
            int32_t body = dfa_lower(b, p, n->child, split, 0);
            if (!b->ok) return -1;
            b->nodes[split].out1 = body;
            cur_next = split;
        } else {
            uint32_t opt = n->max_rep - n->min_rep;
            for (uint32_t k = 0; k < opt; k++) {
                int32_t body = dfa_lower(b, p, n->child, cur_next, 0);
                if (!b->ok) return -1;
                cur_next = dfa_add_node(b, NFA_EPS2, body, cur_next);
                if (!b->ok) return -1;
            }
        }
        for (uint32_t k = 0; k < n->min_rep; k++) {
            cur_next = dfa_lower(b, p, n->child, cur_next, at_start && k == n->min_rep - 1);
            if (!b->ok) return -1;
        }
        return cur_next;
    }
    }
    b->ok = 0;
    return -1;
}

static DfaSet dfa_eps_closure(const DfaBuilder *b, DfaSet set, int at_eof) {
    DfaSet visited = set;
    DfaSet stack = set;
    while (stack.lo | stack.hi) {
        int bit;
        if (stack.lo) {
            bit = __builtin_ctzll(stack.lo);
            stack.lo &= stack.lo - 1u;
        } else {
            bit = 64 + __builtin_ctzll(stack.hi);
            stack.hi &= stack.hi - 1u;
        }
        const NfaNode *nd = &b->nodes[bit];
        if (nd->kind == NFA_EPS || (nd->kind == NFA_END_ANCHOR && at_eof)) {
            DfaSet nb = dfa_set_bit(nd->out1);
            if (((visited.lo & nb.lo) | (visited.hi & nb.hi)) == 0) {
                visited.lo |= nb.lo; visited.hi |= nb.hi;
                stack.lo |= nb.lo; stack.hi |= nb.hi;
            }
        } else if (nd->kind == NFA_EPS2) {
            DfaSet nb1 = dfa_set_bit(nd->out1);
            if (((visited.lo & nb1.lo) | (visited.hi & nb1.hi)) == 0) {
                visited.lo |= nb1.lo; visited.hi |= nb1.hi;
                stack.lo |= nb1.lo; stack.hi |= nb1.hi;
            }
            DfaSet nb2 = dfa_set_bit(nd->out2);
            if (((visited.lo & nb2.lo) | (visited.hi & nb2.hi)) == 0) {
                visited.lo |= nb2.lo; visited.hi |= nb2.hi;
                stack.lo |= nb2.lo; stack.hi |= nb2.hi;
            }
        }
    }
    return visited;
}

static ChRegexDfa *dfa_build(const ReParser *p, int32_t root) {
    /* Cannot build DFA if root has ^ on only one branch of an alternation */
    DfaBuilder b; /* dfa_add_node initializes each node */
    b.count = 0;
    b.ok = 1;
    b.has_alt = b.has_bol = b.has_eol = b.has_non_ascii = 0;
    int32_t match_node = dfa_add_node(&b, NFA_MATCH, -1, -1);
    int32_t start_node = dfa_lower(&b, p, root, match_node, 1);
    if (!b.ok || start_node < 0) return NULL;
    if (b.has_bol && !ast_starts_with_bol(p, root)) return NULL;

    uint8_t (*trans_buf)[128] = (uint8_t (*)[128])malloc((size_t)CH_RE_DFA_MAX_STATES * 128u);
    if (!trans_buf) return NULL;
    uint64_t accept[4] = {0, 0, 0, 0};
    uint64_t accept_eof[4] = {0, 0, 0, 0};

    DfaSet states[CH_RE_DFA_MAX_STATES];
    DfaSet start_set = dfa_eps_closure(&b, dfa_set_bit(start_node), 0);
    states[0] = start_set;
    uint32_t num_states = 1;
    uint64_t first_mask[2] = {0, 0};
    int prefix_free = 1;

    for (uint32_t s = 0; s < num_states; s++) {
        DfaSet cur = states[s];
        if (dfa_set_has(cur, match_node)) dfa_bit_set(accept, (uint8_t)s);
        DfaSet eof_cl = dfa_eps_closure(&b, cur, 1);
        if (dfa_set_has(eof_cl, match_node)) dfa_bit_set(accept_eof, (uint8_t)s);

        const NfaNode *mask_nodes[CH_RE_DFA_MAX_NFA];
        int mask_node_count = 0;
        for (DfaSet t = cur; t.lo | t.hi;) {
            int bit;
            if (t.lo) { bit = __builtin_ctzll(t.lo); t.lo &= t.lo - 1u; }
            else { bit = 64 + __builtin_ctzll(t.hi); t.hi &= t.hi - 1u; }
            if (b.nodes[bit].kind == NFA_MASK) mask_nodes[mask_node_count++] = &b.nodes[bit];
        }

        /* Characters that are in the same masks have the same next state. So each step takes the
         * lowest character that is left, and all characters of its class. States get their numbers in
         * the order of the lowest character that leads to them. */
        memset(trans_buf[s], CH_RE_DFA_DEAD, 128u);
        uint64_t left[2] = {UINT64_MAX, UINT64_MAX};
        while (left[0] | left[1]) {
            uint32_t ch = left[0] ? (uint32_t)__builtin_ctzll(left[0]) : 64u + (uint32_t)__builtin_ctzll(left[1]);
            uint64_t cls[2] = {left[0], left[1]};
            DfaSet next_raw = {0, 0};
            for (int i = 0; i < mask_node_count; i++) {
                const NfaNode *nd = mask_nodes[i];
                if (mask_test(nd->mask, ch)) {
                    DfaSet nb = dfa_set_bit(nd->out1);
                    next_raw.lo |= nb.lo; next_raw.hi |= nb.hi;
                    cls[0] &= nd->mask[0]; cls[1] &= nd->mask[1];
                } else {
                    cls[0] &= ~nd->mask[0]; cls[1] &= ~nd->mask[1];
                }
            }
            left[0] &= ~cls[0]; left[1] &= ~cls[1];
            if (dfa_set_empty(next_raw)) continue;
            DfaSet next_set = dfa_eps_closure(&b, next_raw, 0);
            uint8_t found = CH_RE_DFA_DEAD;
            for (uint32_t k = 0; k < num_states; k++) {
                if (dfa_set_eq(states[k], next_set)) { found = (uint8_t)k; break; }
            }
            if (found == CH_RE_DFA_DEAD) {
                if (num_states >= CH_RE_DFA_MAX_STATES) {
                    free(trans_buf);
                    return NULL;
                }
                found = (uint8_t)num_states;
                states[num_states++] = next_set;
            }
            if (s == 0) { first_mask[0] |= cls[0]; first_mask[1] |= cls[1]; }
            if (dfa_bit_test(accept, (uint8_t)s)) prefix_free = 0;
            for (uint64_t m = cls[0]; m; m &= m - 1u) trans_buf[s][__builtin_ctzll(m)] = found;
            for (uint64_t m = cls[1]; m; m &= m - 1u) trans_buf[s][64 + __builtin_ctzll(m)] = found;
        }
    }

    ChRegexDfa *dfa = (ChRegexDfa *)malloc(sizeof(ChRegexDfa) + (size_t)num_states * 128u);
    if (!dfa) {
        free(trans_buf);
        return NULL;
    }
    memcpy(dfa->accept, accept, sizeof(accept));
    memcpy(dfa->accept_eof, accept_eof, sizeof(accept_eof));
    memcpy(dfa->first_mask, first_mask, sizeof(first_mask));
    dfa->num_states = (uint8_t)num_states;
    dfa->anchored_start = b.has_bol ? 1u : 0u;
    int any_accept = ((accept[0] | accept[1] | accept[2] | accept[3]) != 0);
    dfa->has_non_empty_accept = any_accept ? 1u : 0u;
    dfa->ascii_only = b.has_non_ascii ? 0u : 1u;
    memset(dfa->pad_, 0, sizeof(dfa->pad_));

    /* exact_end is provably true if there is no alternation (pure greedy chain),
     * OR every accepting state has no non-dead outgoing transitions (prefix-free),
     * OR acceptance only occurs at EOF (any_accept == 0). */
    dfa->exact_end = (!b.has_alt || !any_accept || prefix_free) ? 1u : 0u;
    memcpy(dfa->trans, trans_buf, (size_t)num_states * 128u);
    free(trans_buf);
    return dfa;
}

/* Run DFA starting at exact offset pos. Returns match end (>= pos) or -1. A non-ASCII byte ends the
 * match, so only a DFA with ascii_only can run on a subject that is not ASCII. */
static inline int32_t dfa_match_at(const ChRegexDfa *dfa, const uint8_t *s, size_t len, size_t pos) {
    uint8_t st = 0;
    int32_t last_acc = dfa_bit_test(dfa->accept, 0) ? (int32_t)pos : -1;
    size_t i = pos;
    while (i < len) {
        uint8_t c = s[i];
        if (c >= 128) return last_acc;
        st = dfa->trans[st][c];
        if (st == CH_RE_DFA_DEAD) return last_acc;
        i++;
        if (dfa_bit_test(dfa->accept, st)) last_acc = (int32_t)i;
    }
    if (dfa_bit_test(dfa->accept_eof, st)) last_acc = (int32_t)len;
    return last_acc;
}

/* Search using DFA from start_pos. Writes [out_start, out_end) and returns 1/0. */
static int32_t dfa_search(
    const ChRegexDfa *dfa,
    const uint8_t *s,
    size_t len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_start,
    int32_t *out_end
) {
    if (dfa->anchored_start) {
        if (start_pos > 0) return 0;
        int32_t end = dfa_match_at(dfa, s, len, 0);
        if (end >= 0) {
            if (out_start) *out_start = 0;
            if (out_end) *out_end = end;
            return 1;
        }
        return 0;
    }
    if (sticky) {
        int32_t end = dfa_match_at(dfa, s, len, start_pos);
        if (end >= 0) {
            if (out_start) *out_start = (int32_t)start_pos;
            if (out_end) *out_end = end;
            return 1;
        }
        return 0;
    }
    int can_empty_start = dfa_bit_test(dfa->accept, 0);
    int can_eof_start = dfa_bit_test(dfa->accept_eof, 0);
    int single = (!can_empty_start && !can_eof_start) ? mask_single_byte(dfa->first_mask) : -1;
    size_t pos = start_pos;
    while (pos <= len) {
        if (single >= 0) {
            if (pos >= len) return 0;
            const uint8_t *hit = (const uint8_t *)memchr(s + pos, single, len - pos);
            if (!hit) return 0;
            pos = (size_t)(hit - s);
        } else if (!can_empty_start && !can_eof_start) {
            pos = ch_re_find_mask(dfa->first_mask, s, len, pos);
            if (pos >= len) return 0;
        }
        int32_t end = dfa_match_at(dfa, s, len, pos);
        if (end >= 0) {
            if (out_start) *out_start = (int32_t)pos;
            if (out_end) *out_end = end;
            return 1;
        }
        pos++;
    }
    return 0;
}

/* ============================================================================
 * 64-State Bit-Parallel Glushkov NFA (Tier 1b)
 * ============================================================================
 * Fallback when Tier-1 subset-construction DFA cannot be built (state explosion
 * past 255 states, lazy quantifiers, or bounded repeats beyond DFA limits), as
 * long as the pattern has at most 64 character-consuming positions and uses no
 * lookarounds, backreferences, multiline anchors, or word boundaries.
 *
 * Uses a position (Glushkov) automaton with zero runtime epsilon transitions:
 *   - Sequential edges (i -> i + 1) advance via `(active & shift_mask) << 1`.
 *   - Self-loops (i -> i) advance via `active & self_mask`.
 *   - Only non-trivial jumps consult `jump_follow[]`.
 * Unanchored search runs strictly in O(N) time (forward scan with NEON/memchr
 * first-byte skipping when idle, plus reverse Glushkov scan for exact leftmost
 * start when needed). */

#define CH_RE_BIT_NFA_MAX_POS 64

typedef struct {
    uint64_t char_mask[256];     /* bit i set iff position i matches byte c (128..255 are 0) */
    uint64_t first;              /* starting positions */
    uint64_t last;               /* accepting positions (non-EOF) */
    uint64_t last_eof;           /* additional accepting positions at EOF ($) */
    uint64_t shift_mask;         /* bits i where (i + 1) in follow[i] */
    uint64_t self_mask;          /* bits i where i in follow[i] */
    uint64_t common_jump_src;    /* bits i sharing one common extra_follow target (e.g. a.{0,12}Z) */
    uint64_t common_jump_dst;    /* shared target bitmask for common_jump_src */
    uint64_t jump_mask;          /* remaining bits i where extra_follow[i] != 0 */
    uint64_t rev_shift_mask;     /* bits i where (i - 1) in rev_follow[i] */
    uint64_t rev_jump_mask;      /* bits i where rev_extra_follow[i] != 0 */
    uint64_t first_char_mask[2]; /* 128-bit ASCII mask for NEON skipping */
    int32_t first_single_byte;   /* -1 or single ASCII byte for memchr skipping */
    int32_t last_single_byte;    /* -1 or single ASCII byte required at match end (non-EOF) */
    int32_t fixed_len;           /* >= 0 if every match has exact length fixed_len, else -1 */
    int32_t max_len;             /* >= 0 if finite maximum match length, else -1 */
    uint8_t num_pos;             /* 1..64 */
    uint8_t anchored_start;      /* 1 if pattern starts with ^ (non-m) */
    uint8_t can_empty;           /* 1 if pattern matches "" anywhere */
    uint8_t can_empty_eof;       /* 1 if pattern matches "" at EOF ($) */
    uint8_t exact_end;           /* 1 if bit_nfa_match_at end equals ECMA-262 end */
    uint8_t ascii_only;          /* 1 if no non-ASCII char can match (safe on WTF-8) */
    uint8_t skip_first_mask;     /* 1 if first_char_mask is sparse enough for NEON skipping */
    uint8_t pad_;
    uint64_t jump_follow[CH_RE_BIT_NFA_MAX_POS];
    uint64_t rev_jump_follow[CH_RE_BIT_NFA_MAX_POS];
} ChRegexBitNfa;

typedef struct {
    uint64_t first;
    uint64_t last;
    uint64_t last_eof;
    uint8_t nullable;
    uint8_t nullable_eof;
    int32_t fixed_len;
    int32_t max_len;
} BpFrag;

typedef struct {
    uint64_t char_mask[128];
    uint64_t follow[CH_RE_BIT_NFA_MAX_POS];
    int32_t num_pos;
    int ok;
    int has_bol;
    int has_eol;
    int has_non_ascii;
} BpBuilder;

static inline BpFrag bp_frag_empty(void) {
    BpFrag f = { 0ULL, 0ULL, 0ULL, 1u, 0u, 0, 0 };
    return f;
}

static inline BpFrag bp_frag_dead(void) {
    BpFrag f = { 0ULL, 0ULL, 0ULL, 0u, 0u, -1, -1 };
    return f;
}

static BpFrag bp_seq_combine(BpBuilder *b, BpFrag a, BpFrag c) {
    BpFrag r;
    int a_can_enter_c = (a.last != 0ULL || a.nullable != 0u);
    if (!a_can_enter_c) {
        r.first = a.first;
        r.last = 0ULL;
        r.last_eof = (c.nullable || c.nullable_eof) ? a.last_eof : 0ULL;
        r.nullable = 0u;
        r.nullable_eof = (a.nullable_eof && (c.nullable || c.nullable_eof)) ? 1u : 0u;
        if (r.last_eof == 0ULL && !r.nullable_eof) {
            r.fixed_len = -1;
            r.max_len = -1;
        } else {
            r.fixed_len = (a.fixed_len >= 0 && c.fixed_len >= 0) ? (a.fixed_len + c.fixed_len) : -1;
            r.max_len = (a.max_len >= 0 && c.max_len >= 0) ? (a.max_len + c.max_len) : -1;
        }
        return r;
    }
    if (c.first != 0ULL) {
        for (uint64_t t = a.last; t; t &= t - 1u) {
            b->follow[__builtin_ctzll(t)] |= c.first;
        }
    }
    r.first = a.first | (a.nullable ? c.first : 0ULL);
    r.last = c.last | (c.nullable ? a.last : 0ULL);
    r.last_eof = c.last_eof |
                 ((c.nullable || c.nullable_eof) ? a.last_eof : 0ULL) |
                 (c.nullable_eof ? a.last : 0ULL);
    r.nullable = (a.nullable && c.nullable) ? 1u : 0u;
    r.nullable_eof = ((a.nullable && c.nullable_eof) ||
                      (a.nullable_eof && (c.nullable || c.nullable_eof))) ? 1u : 0u;
    r.fixed_len = (a.fixed_len >= 0 && c.fixed_len >= 0) ? (a.fixed_len + c.fixed_len) : -1;
    r.max_len = (a.max_len >= 0 && c.max_len >= 0) ? (a.max_len + c.max_len) : -1;
    return r;
}

static BpFrag bp_add_pos(BpBuilder *b, const uint64_t mask[2]) {
    if (!b->ok || b->num_pos >= CH_RE_BIT_NFA_MAX_POS) {
        b->ok = 0;
        return bp_frag_dead();
    }
    int32_t pos = b->num_pos++;
    uint64_t bit = (uint64_t)1u << (unsigned)pos;
    for (uint64_t m = mask[0]; m; m &= m - 1u) {
        b->char_mask[__builtin_ctzll(m)] |= bit;
    }
    for (uint64_t m = mask[1]; m; m &= m - 1u) {
        b->char_mask[64 + __builtin_ctzll(m)] |= bit;
    }
    BpFrag f = { bit, bit, 0ULL, 0u, 0u, 1, 1 };
    return f;
}

static BpFrag bit_nfa_lower(BpBuilder *b, const ReParser *p, int32_t id, int at_start, int depth) {
    if (!b->ok || depth > 64) {
        b->ok = 0;
        return bp_frag_dead();
    }
    const ReNode *n = &p->nodes[id];
    int icase = (p->flags & CH_RE_FLAG_ICASE) != 0;
    int dotall = (p->flags & CH_RE_FLAG_DOTALL) != 0;
    int multiline = (p->flags & CH_RE_FLAG_MULTILINE) != 0;

    switch (n->kind) {
    case NODE_EMPTY:
        return bp_frag_empty();
    case NODE_FAIL:
        b->ok = 0;
        return bp_frag_dead();
    case NODE_BOL:
        if (multiline || !at_start) { b->ok = 0; return bp_frag_dead(); }
        b->has_bol = 1;
        return bp_frag_empty();
    case NODE_EOL:
        if (multiline) { b->ok = 0; return bp_frag_dead(); }
        b->has_eol = 1;
        {
            BpFrag f = { 0ULL, 0ULL, 0ULL, 0u, 1u, 0, 0 };
            return f;
        }
    case NODE_WB:
    case NODE_NWB:
    case NODE_BACKREF:
    case NODE_LOOKAHEAD:
    case NODE_LOOKBEHIND:
        b->ok = 0;
        return bp_frag_dead();
    case NODE_CHAR: {
        if (n->val >= 128) { b->ok = 0; return bp_frag_dead(); }
        uint64_t m[2] = { 0ULL, 0ULL };
        mask_add_char(m, (uint32_t)n->val, icase);
        return bp_add_pos(b, m);
    }
    case NODE_DOT: {
        uint64_t m[2] = { 0ULL, 0ULL };
        mask_add_dot(m, dotall);
        b->has_non_ascii = 1;
        return bp_add_pos(b, m);
    }
    case NODE_CLASS: {
        if (p->masks[n->val].non_ascii_mode != 0) b->has_non_ascii = 1;
        return bp_add_pos(b, p->masks[n->val].m);
    }
    case NODE_CAPTURE:
        return bit_nfa_lower(b, p, n->child, at_start, depth + 1);
    case NODE_SEQ: {
        BpFrag cur = bp_frag_empty();
        int first_item = 1;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            BpFrag item = bit_nfa_lower(b, p, c, at_start && first_item, depth + 1);
            if (!b->ok) return bp_frag_dead();
            cur = first_item ? item : bp_seq_combine(b, cur, item);
            first_item = 0;
        }
        return cur;
    }
    case NODE_ALT: {
        BpFrag acc = bp_frag_dead();
        int first_branch = 1;
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            BpFrag br = bit_nfa_lower(b, p, c, at_start, depth + 1);
            if (!b->ok) return bp_frag_dead();
            if (first_branch) {
                acc = br;
                first_branch = 0;
            } else {
                acc.first |= br.first;
                acc.last |= br.last;
                acc.last_eof |= br.last_eof;
                acc.nullable = (acc.nullable || br.nullable) ? 1u : 0u;
                acc.nullable_eof = (acc.nullable_eof || br.nullable_eof) ? 1u : 0u;
                if (acc.fixed_len != br.fixed_len) acc.fixed_len = -1;
                if (acc.max_len < 0 || br.max_len < 0) acc.max_len = -1;
                else if (br.max_len > acc.max_len) acc.max_len = br.max_len;
            }
        }
        if (first_branch) return bp_frag_empty();
        if (acc.nullable) acc.nullable_eof = 0u;
        return acc;
    }
    case NODE_QUANT: {
        if (n->max_rep == 0u) return bp_frag_empty();
        if (n->min_rep > CH_RE_BIT_NFA_MAX_POS) { b->ok = 0; return bp_frag_dead(); }
        if (n->max_rep != CH_RE_INF && n->max_rep > CH_RE_BIT_NFA_MAX_POS) { b->ok = 0; return bp_frag_dead(); }

        if (n->max_rep == CH_RE_INF) {
            BpFrag cur = bp_frag_empty();
            int has_cur = 0;
            if (n->min_rep >= 2u) {
                for (uint32_t k = 0; k < n->min_rep - 1u; k++) {
                    BpFrag rep = bit_nfa_lower(b, p, n->child, at_start && k == 0u, depth + 1);
                    if (!b->ok) return bp_frag_dead();
                    cur = has_cur ? bp_seq_combine(b, cur, rep) : rep;
                    has_cur = 1;
                }
            }
            BpFrag loop = bit_nfa_lower(b, p, n->child, 0, depth + 1);
            if (!b->ok) return bp_frag_dead();
            if (loop.first != 0ULL) {
                for (uint64_t t = loop.last; t; t &= t - 1u) {
                    b->follow[__builtin_ctzll(t)] |= loop.first;
                }
            }
            if (n->min_rep == 0u) {
                loop.nullable = 1u;
                loop.nullable_eof = 0u;
            }
            loop.fixed_len = -1;
            loop.max_len = -1;
            return has_cur ? bp_seq_combine(b, cur, loop) : loop;
        }

        /* Bounded repeat: min_rep mandatory copies + (max_rep - min_rep) right-nested optional copies. */
        BpFrag cur = bp_frag_empty();
        int has_cur = 0;
        for (uint32_t k = 0; k < n->min_rep; k++) {
            BpFrag rep = bit_nfa_lower(b, p, n->child, at_start && k == 0u, depth + 1);
            if (!b->ok) return bp_frag_dead();
            cur = has_cur ? bp_seq_combine(b, cur, rep) : rep;
            has_cur = 1;
        }
        uint32_t opt = n->max_rep - n->min_rep;
        if (opt > 0u) {
            BpFrag opt_frags[CH_RE_BIT_NFA_MAX_POS];
            for (uint32_t k = 0; k < opt; k++) {
                opt_frags[k] = bit_nfa_lower(b, p, n->child, 0, depth + 1);
                if (!b->ok) return bp_frag_dead();
            }
            BpFrag tail = opt_frags[opt - 1u];
            tail.nullable = 1u;
            tail.nullable_eof = 0u;
            tail.fixed_len = -1;
            for (uint32_t k = opt - 1u; k > 0u; k--) {
                tail = bp_seq_combine(b, opt_frags[k - 1u], tail);
                tail.nullable = 1u;
                tail.nullable_eof = 0u;
                tail.fixed_len = -1;
            }
            cur = has_cur ? bp_seq_combine(b, cur, tail) : tail;
            cur.fixed_len = -1;
        }
        return cur;
    }
    }
    b->ok = 0;
    return bp_frag_dead();
}

static ChRegexBitNfa *bit_nfa_build(const ReParser *p, int32_t root) {
    BpBuilder b;
    memset(&b, 0, sizeof(b));
    b.ok = 1;

    BpFrag frag = bit_nfa_lower(&b, p, root, 1, 0);
    if (!b.ok || b.num_pos <= 0 || frag.first == 0ULL) return NULL;
    if (b.has_bol && !ast_starts_with_bol(p, root)) return NULL;
    if (frag.last == 0ULL && frag.last_eof == 0ULL && !frag.nullable && !frag.nullable_eof) return NULL;

    ChRegexBitNfa *bp = (ChRegexBitNfa *)calloc(1, sizeof(ChRegexBitNfa));
    if (!bp) return NULL;

    memcpy(bp->char_mask, b.char_mask, sizeof(b.char_mask));
    bp->first = frag.first;
    bp->last = frag.last;
    bp->last_eof = frag.last_eof;
    bp->num_pos = (uint8_t)b.num_pos;
    bp->anchored_start = b.has_bol ? 1u : 0u;
    bp->can_empty = frag.nullable;
    bp->can_empty_eof = (!frag.nullable && frag.nullable_eof) ? 1u : 0u;
    bp->ascii_only = b.has_non_ascii ? 0u : 1u;
    bp->fixed_len = frag.fixed_len;
    bp->max_len = frag.max_len;

    /* exact_end is provably equal to ECMA-262 backtracking if every match has a fixed length
     * or if acceptance occurs exclusively at EOF ($). Otherwise bit_nfa acts as an O(N) boolean
     * test and leftmost-start accelerator for Tier 2. */
    bp->exact_end = (frag.fixed_len >= 0 || (frag.last == 0ULL && !frag.nullable)) ? 1u : 0u;

    /* Compute forward shift/self/jump decomposition and reverse follow sets. */
    uint64_t rev_follow[CH_RE_BIT_NFA_MAX_POS];
    memset(rev_follow, 0, sizeof(rev_follow));
    for (int32_t i = 0; i < b.num_pos; i++) {
        uint64_t f = b.follow[i];
        uint64_t self_bit = (uint64_t)1u << (unsigned)i;
        uint64_t next_bit = (i + 1 < CH_RE_BIT_NFA_MAX_POS) ? ((uint64_t)1u << (unsigned)(i + 1)) : 0ULL;
        if (f & self_bit) bp->self_mask |= self_bit;
        if (next_bit && (f & next_bit)) bp->shift_mask |= self_bit;
        uint64_t extra = f & ~(self_bit | next_bit);
        if (extra) {
            bp->jump_mask |= self_bit;
            bp->jump_follow[i] = extra;
        }
        for (uint64_t t = f; t; t &= t - 1u) {
            rev_follow[__builtin_ctzll(t)] |= self_bit;
        }
    }
    /* Fold the most common shared extra_follow target (e.g. all optional positions jumping to a
     * common suffix in /a.{0,12}Z/ or /(foo|bar|baz)X/) into a single branchless O(1) mask op. */
    if (bp->jump_mask != 0ULL) {
        uint64_t best_dst = 0ULL;
        int best_cnt = 0;
        for (uint64_t t = bp->jump_mask; t; t &= t - 1u) {
            uint64_t cand = bp->jump_follow[__builtin_ctzll(t)];
            int cnt = 0;
            for (uint64_t u = bp->jump_mask; u; u &= u - 1u) {
                if (bp->jump_follow[__builtin_ctzll(u)] == cand) cnt++;
            }
            if (cnt > best_cnt) {
                best_cnt = cnt;
                best_dst = cand;
            }
        }
        if (best_cnt >= 1) {
            uint64_t src = 0ULL;
            for (uint64_t t = bp->jump_mask; t; t &= t - 1u) {
                int bit = __builtin_ctzll(t);
                if (bp->jump_follow[bit] == best_dst) {
                    src |= (uint64_t)1u << (unsigned)bit;
                    bp->jump_follow[bit] = 0ULL;
                }
            }
            bp->common_jump_src = src;
            bp->common_jump_dst = best_dst;
            bp->jump_mask &= ~src;
        }
    }
    bp->rev_shift_mask = bp->shift_mask << 1;
    for (int32_t i = 0; i < b.num_pos; i++) {
        uint64_t rf = rev_follow[i];
        uint64_t self_bit = (uint64_t)1u << (unsigned)i;
        uint64_t prev_bit = (i > 0) ? ((uint64_t)1u << (unsigned)(i - 1)) : 0ULL;
        uint64_t extra = rf & ~(self_bit | prev_bit);
        if (extra) {
            bp->rev_jump_mask |= self_bit;
            bp->rev_jump_follow[i] = extra;
        }
    }

    /* Precompute 128-bit ASCII mask of bytes matching any starting position. */
    uint64_t fcm[2] = { 0ULL, 0ULL };
    for (uint32_t c = 0; c < 128u; c++) {
        if (bp->char_mask[c] & bp->first) mask_set(fcm, (uint8_t)c);
    }
    bp->first_char_mask[0] = fcm[0];
    bp->first_char_mask[1] = fcm[1];
    bp->first_single_byte = mask_single_byte(fcm);
    int fcm_pop = __builtin_popcountll(fcm[0]) + __builtin_popcountll(fcm[1]);
    bp->skip_first_mask = (fcm_pop <= 16) ? 1u : 0u;

    /* Precompute required single ending byte when every match ends at bp->last (not EOF / empty). */
    bp->last_single_byte = -1;
    if (bp->last != 0ULL && bp->last_eof == 0ULL && !bp->can_empty && !bp->can_empty_eof) {
        uint64_t lcm[2] = { 0ULL, 0ULL };
        for (uint32_t c = 0; c < 128u; c++) {
            if (bp->char_mask[c] & bp->last) mask_set(lcm, (uint8_t)c);
        }
        bp->last_single_byte = mask_single_byte(lcm);
    }
    return bp;
}

static inline uint64_t bit_nfa_step_fwd(const ChRegexBitNfa *bp, uint64_t active) {
    uint64_t next = ((active & bp->shift_mask) << 1) | (active & bp->self_mask);
    if (active & bp->common_jump_src) next |= bp->common_jump_dst;
    uint64_t j = active & bp->jump_mask;
    while (j) {
        int bit = __builtin_ctzll(j);
        j &= j - 1u;
        next |= bp->jump_follow[bit];
    }
    return next;
}

static inline uint64_t bit_nfa_step_rev(const ChRegexBitNfa *bp, uint64_t active) {
    uint64_t prev = ((active & bp->rev_shift_mask) >> 1) | (active & bp->self_mask);
    uint64_t j = active & bp->rev_jump_mask;
    while (j) {
        int bit = __builtin_ctzll(j);
        j &= j - 1u;
        prev |= bp->rev_jump_follow[bit];
    }
    return prev;
}

/* Run bit-parallel NFA starting at exact offset pos. Returns longest match end (>= pos) or -1.
 * Non-ASCII bytes map to char_mask[c] == 0, so ascii_only patterns run safely on WTF-8 bytes. */
static inline int32_t bit_nfa_match_at(const ChRegexBitNfa *bp, const uint8_t *s, size_t len, size_t pos) {
    int32_t last_acc = bp->can_empty ? (int32_t)pos : -1;
    if (pos == len) {
        if (bp->can_empty_eof) return (int32_t)len;
        return last_acc;
    }
    const uint64_t *const cm = bp->char_mask;
    uint64_t active = bp->first & cm[s[pos]];
    if (active == 0ULL) return last_acc;
    size_t i = pos + 1u;
    if (active & bp->last) last_acc = (int32_t)i;
    while (i < len) {
        active = bit_nfa_step_fwd(bp, active) & cm[s[i]];
        if (active == 0ULL) return last_acc;
        i++;
        if (active & bp->last) last_acc = (int32_t)i;
    }
    if (active & bp->last_eof) last_acc = (int32_t)len;
    return last_acc;
}

/* Check whether any match starts at exact offset pos and accepts at or before limit. */
static inline int bit_nfa_exists_bounded(
    const ChRegexBitNfa *bp,
    const uint8_t *s,
    size_t pos,
    size_t limit,
    int at_eof
) {
    const uint64_t *const cm = bp->char_mask;
    uint64_t active = bp->first & cm[s[pos]];
    if (active == 0ULL) return 0;
    if (active & bp->last) return 1;
    if (bp->jump_mask == 0ULL) {
        const uint64_t sm = bp->shift_mask;
        const uint64_t sf = bp->self_mask;
        const uint64_t cjs = bp->common_jump_src;
        const uint64_t cjd = bp->common_jump_dst;
        const uint64_t last = bp->last;
        for (size_t i = pos + 1u; i < limit; i++) {
            uint64_t next = ((active & sm) << 1) | (active & sf);
            if (active & cjs) next |= cjd;
            active = next & cm[s[i]];
            if (active == 0ULL) return 0;
            if (active & last) return 1;
        }
    } else {
        const uint64_t last = bp->last;
        for (size_t i = pos + 1u; i < limit; i++) {
            active = bit_nfa_step_fwd(bp, active) & cm[s[i]];
            if (active == 0ULL) return 0;
            if (active & last) return 1;
        }
    }
    return (at_eof && (active & bp->last_eof) != 0ULL) ? 1 : 0;
}

/* O(N) unanchored / anchored search using the bit-parallel Glushkov NFA.
 * Writes exact leftmost start (*out_start) and longest match end (*out_end) when non-NULL. */
static int32_t bit_nfa_search(
    const ChRegexBitNfa *bp,
    const uint8_t *s,
    size_t len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_start,
    int32_t *out_end
) {
    if (bp->anchored_start) {
        if (start_pos > 0u) return 0;
        if (!out_start && !out_end && bp->can_empty) return 1;
        int32_t end = bit_nfa_match_at(bp, s, len, 0u);
        if (end >= 0) {
            if (out_start) *out_start = 0;
            if (out_end) *out_end = end;
            return 1;
        }
        return 0;
    }
    if (sticky) {
        if (!out_start && !out_end && bp->can_empty) return 1;
        int32_t end = bit_nfa_match_at(bp, s, len, start_pos);
        if (end >= 0) {
            if (out_start) *out_start = (int32_t)start_pos;
            if (out_end) *out_end = end;
            return 1;
        }
        return 0;
    }
    if (bp->can_empty) {
        if (out_start) *out_start = (int32_t)start_pos;
        if (out_end) *out_end = bit_nfa_match_at(bp, s, len, start_pos);
        return 1;
    }

    /* Fast single-ending-byte pre-check: if every match ends at one ASCII byte, memchr rejects
     * non-matching slices in O(N/16) and narrows start_pos for bounded-length patterns. */
    if (bp->last_single_byte >= 0 && (len - start_pos) >= 32u) {
        const uint8_t *last_hit = (const uint8_t *)memchr(s + start_pos, bp->last_single_byte, len - start_pos);
        if (!last_hit) return 0;
        if (bp->max_len > 0) {
            size_t hit_off = (size_t)(last_hit - s);
            if (hit_off + 1u > (size_t)bp->max_len) {
                size_t min_start = hit_off + 1u - (size_t)bp->max_len;
                if (min_start > start_pos) start_pos = min_start;
            }
        }
    }

    const uint64_t *const cm = bp->char_mask;
    const uint64_t first = bp->first;
    const uint64_t last = bp->last;
    const int single = bp->first_single_byte;
    const int skip_mask = bp->skip_first_mask;

    uint64_t active = 0ULL;
    size_t epoch_start = start_pos;
    uint64_t multi_start = 0ULL;
    size_t i = start_pos;
    size_t first_end = 0u;
    int found = 0;
    int found_eof = 0;

    if (bp->jump_mask == 0ULL && single < 0 && !skip_mask) {
        /* Dense first-byte, jump-free fast loop: zero NEON setup thrashing, branchless step. */
        const uint64_t sm = bp->shift_mask;
        const uint64_t sf = bp->self_mask;
        const uint64_t cjs = bp->common_jump_src;
        const uint64_t cjd = bp->common_jump_dst;
        while (i < len) {
            uint64_t mask = cm[s[i]];
            if (__builtin_expect(active == 0ULL, 0)) {
                epoch_start = i;
                multi_start = 0ULL;
                active = first & mask;
            } else {
                multi_start |= (first & mask);
                uint64_t next = first | ((active & sm) << 1) | (active & sf) | ((active & cjs) ? cjd : 0ULL);
                active = next & mask;
            }
            i++;
            if (__builtin_expect((active & last) != 0ULL, 0)) {
                first_end = i;
                found = 1;
                break;
            }
        }
    } else if (bp->jump_mask == 0ULL) {
        const uint64_t sm = bp->shift_mask;
        const uint64_t sf = bp->self_mask;
        const uint64_t cjs = bp->common_jump_src;
        const uint64_t cjd = bp->common_jump_dst;
        while (i < len) {
            if (__builtin_expect(active == 0ULL, 0)) {
                if (single >= 0) {
                    const uint8_t *hit = (const uint8_t *)memchr(s + i, single, len - i);
                    if (!hit) { i = len; break; }
                    i = (size_t)(hit - s);
                } else {
                    i = ch_re_find_mask(bp->first_char_mask, s, len, i);
                    if (i >= len) break;
                }
                epoch_start = i;
                multi_start = 0ULL;
                active = first & cm[s[i]];
            } else {
                uint64_t mask = cm[s[i]];
                multi_start |= (first & mask);
                uint64_t next = first | ((active & sm) << 1) | (active & sf) | ((active & cjs) ? cjd : 0ULL);
                active = next & mask;
            }
            i++;
            if (__builtin_expect((active & last) != 0ULL, 0)) {
                first_end = i;
                found = 1;
                break;
            }
        }
    } else {
        while (i < len) {
            if (__builtin_expect(active == 0ULL, 0)) {
                if (single >= 0) {
                    const uint8_t *hit = (const uint8_t *)memchr(s + i, single, len - i);
                    if (!hit) { i = len; break; }
                    i = (size_t)(hit - s);
                } else if (skip_mask) {
                    i = ch_re_find_mask(bp->first_char_mask, s, len, i);
                    if (i >= len) break;
                }
                epoch_start = i;
                multi_start = 0ULL;
                active = first & cm[s[i]];
            } else {
                uint64_t mask = cm[s[i]];
                multi_start |= (first & mask);
                active = (first | bit_nfa_step_fwd(bp, active)) & mask;
            }
            i++;
            if (__builtin_expect((active & last) != 0ULL, 0)) {
                first_end = i;
                found = 1;
                break;
            }
        }
    }

    if (!found) {
        if (active & bp->last_eof) {
            first_end = len;
            found = 1;
            found_eof = 1;
        } else if (bp->can_empty_eof) {
            if (out_start) *out_start = (int32_t)len;
            if (out_end) *out_end = (int32_t)len;
            return 1;
        } else {
            return 0;
        }
    }

    /* Existence-only test(): complete in a single O(N) forward pass. */
    if (!out_start && !out_end) return 1;

    /* Fixed-length patterns immediately determine both start and end. */
    if (bp->fixed_len > 0) {
        if (out_start) *out_start = (int32_t)(first_end - (size_t)bp->fixed_len);
        if (out_end) *out_end = (int32_t)first_end;
        return 1;
    }

    size_t ms;
    if (multi_start == 0ULL || epoch_start + 1u == first_end ||
        bit_nfa_exists_bounded(bp, s, epoch_start, first_end, found_eof && first_end == len)) {
        ms = epoch_start;
    } else {
        /* Step 2: advance existing active states (without injecting new starts) to find the last
         * end reachable from any match that began in [epoch_start, first_end - 1]. */
        size_t last_accept_end = first_end;
        int last_accept_eof = found_eof;
        if (!found_eof) {
            uint64_t tail = active;
            size_t j = first_end;
            while (tail != 0ULL && j < len) {
                tail = bit_nfa_step_fwd(bp, tail) & cm[s[j]];
                if (tail == 0ULL) break;
                j++;
                if (tail & last) last_accept_end = j;
            }
            if (j == len && (tail & bp->last_eof)) {
                last_accept_end = len;
                last_accept_eof = 1;
            }
        }
        /* Step 3: reverse Glushkov NFA from last_accept_end down to epoch_start to find exact leftmost start. */
        uint64_t rev_active = 0ULL;
        ms = first_end - 1u;
        for (size_t k = last_accept_end; k > epoch_start; ) {
            k--;
            uint64_t seed = last;
            if (last_accept_eof && k + 1u == len) seed |= bp->last_eof;
            rev_active = (seed | bit_nfa_step_rev(bp, rev_active)) & cm[s[k]];
            if (rev_active & first) ms = k;
        }
    }

    if (out_start) *out_start = (int32_t)ms;
    if (out_end) *out_end = bit_nfa_match_at(bp, s, len, ms);
    return 1;
}

/* ============================================================================
 * Bytecode ISA & Compiler (Tier 2)
 * ============================================================================ */

typedef enum {
    OP_MATCH = 0,
    OP_LOOK_MATCH,
    OP_FAIL,
    OP_CHAR,            /* a = byte */
    OP_CHAR_ICASE,      /* a = lower byte */
    OP_LIT,             /* a = lit_off, b = lit_len */
    OP_LIT_ICASE,       /* a = lit_off (lowercased), b = lit_len */
    OP_DOT,             /* !='\n' && !='\r' */
    OP_ANY,             /* any ASCII byte */
    OP_CLASS,           /* a = mask_idx */
    OP_BOL,             /* a = multiline */
    OP_EOL,             /* a = multiline */
    OP_WB,
    OP_NWB,
    OP_JUMP,            /* a = target_pc */
    OP_SPLIT,           /* a = preferred_pc, b = fallback_pc */
    OP_SAVE,            /* a = slot (0..63) */
    OP_CLEAR_CAPS,      /* a = cap_lo (1..31), b = cap_hi (1..31) */
    OP_BACKREF,         /* a = cap_idx (or bitmask when c==1), b = icase, c = is_mask */
    OP_LOOKAHEAD,       /* a = sub_pc, b = positive (1/0) */
    OP_LOOKBEHIND,      /* a = sub_pc, b = positive (1/0) */
    /* Fused single-token repeat loops (zero per-char backtrack stack) */
    OP_REP_CLASS_GREEDY, /* a = mask_idx, b = min, c = max */
    OP_REP_CLASS_LAZY,   /* a = mask_idx, b = min, c = max */
    OP_REP_CHAR_GREEDY,  /* a = byte (or lower if icase<<8), b = min, c = max */
    OP_REP_CHAR_LAZY,
    OP_REP_DOT_GREEDY,   /* a = dotall, b = min, c = max */
    OP_REP_DOT_LAZY,
    /* General ECMA-262 loop instructions */
    OP_LOOP_INIT,        /* a = loop_id */
    OP_LOOP_STEP,        /* a = loop_id | (greedy << 8) | (exit_pc << 16), b = min, c = max */
    OP_LOOP_CHECK,       /* a = loop_id, b = head_pc */
} ChReOp;

typedef struct {
    uint8_t op;
    uint8_t pad[3];
    uint32_t a;
    uint32_t b;
    uint32_t c;
} ChReInsn;

typedef enum {
    CH_RE_FAST_NONE = 0,
    CH_RE_FAST_NEVER,
    CH_RE_FAST_LITERAL,
    CH_RE_FAST_LITERAL_ICASE,
    CH_RE_FAST_CLASS_PLUS,
    CH_RE_FAST_LAZY_PAIR,
    CH_RE_FAST_TRIM,
} ChReFastKind;

/*
 * A linear pattern: a sequence of steps, where each step matches from `min` to `max` characters of one set.
 * `linear_compile` accepts a pattern only when each step can match in one way: after a loop, no shorter
 * match of the loop lets the next steps match, because they do not accept a character of the loop. So a
 * match needs one pass and no backtracking.
 * @ref LLP 0001#regexp-tiers -- the result is always the one of the backtracking machine
 * Examples: `\?.*$`, `\/\d+$`, `^(\w+)=(.*)$`, `<[^>]+>`.
 */
#define CH_RE_LINEAR_STEPS 16
#define CH_RE_LINEAR_CAPTURES 8

typedef struct {
    uint64_t set[2];
    uint32_t min;
    uint32_t max; /* CH_RE_INF: no limit */
} ChReLinearStep;

typedef struct {
    uint8_t count;
    uint8_t bol;      /* `^` before the first step */
    uint8_t eol;      /* `$` after the last step */
    uint8_t backward; /* With `$` and without `^`: the match is found from the end of the text. */
    uint8_t ascii_only; /* No step accepts a non-ASCII character: the pattern also runs on WTF-8 bytes. */
    uint8_t edge[CH_RE_LINEAR_STEPS + 1]; /* CH_RE_EDGE_... before step i, and after the last step */
    /* Capture c + 1 is the text from the start of step first[c] to the start of step last[c]. */
    uint8_t first[CH_RE_LINEAR_CAPTURES];
    uint8_t last[CH_RE_LINEAR_CAPTURES];
    ChReLinearStep steps[CH_RE_LINEAR_STEPS];
} ChReLinear;

struct ChRegex {
    uint64_t id;           /* monotonic unique id for ABA-safe short-subject cache keys */
    uint8_t flags;
    uint8_t utf8_safe;
    uint8_t utf16_safe;
    uint8_t fast_kind;
    uint8_t fast_bol;      /* requires ^ (non-m) */
    uint8_t fast_eol;      /* requires $ (non-m) */
    uint8_t fast_wb_start; /* requires \b before literal */
    uint8_t fast_wb_end;   /* requires \b after literal */
    uint8_t fast_pair_delim;   /* ASCII delimiter for CH_RE_FAST_LAZY_PAIR */
    uint8_t fast_pair_has_cap; /* 1 if CH_RE_FAST_LAZY_PAIR captures inner span as group 1 */
    uint8_t anchored_start;
    uint8_t anchored_line_start;
    uint8_t has_first_mask;
    uint8_t req_lit_len;
    uint8_t req_is_prefix;
    uint8_t req_lit_icase;
    uint8_t req_lit[32];
    int32_t first_single_byte; /* -1 if not single byte */
    uint64_t first_mask[2];

    int32_t num_captures; /* including group 0 (>= 1) */
    int32_t num_loops;

    /* Fast-path payload */
    uint32_t fast_lit_off;
    uint32_t fast_lit_len;
    uint32_t fast_class_idx;
    uint32_t fast_class_min;
    uint32_t fast_class_max;

    /* Tier 0: the steps of a linear pattern (optional) */
    ChReLinear *linear;

    /* Tier-1 DFA (optional) */
    ChRegexDfa *dfa;

    /* Tier-1b 64-state bit-parallel Glushkov NFA (optional, fallback when DFA cannot build) */
    ChRegexBitNfa *bit_nfa;

    /* Equivalence-class ASCII alphabet (256 bytes, identity on 128..255, optional, immutable after compile) */
    uint8_t *alphabet;

    /* Tier-2 Bytecode program */
    ChReInsn *code;
    uint32_t code_len;
    uint32_t code_cap;

    ReMask *masks;
    int32_t mask_count;

    /* The program for subjects that are not ASCII, when the pattern has a class with a part of the
     * non-ASCII code units. This program has only ASCII masks for such a class. */
    struct ChRegex *wide;

    uint8_t *lit_pool;
    uint32_t lit_len;
    uint32_t lit_cap;
};

static int emit_insn(ChRegex *re, ChReOp op, uint32_t a, uint32_t b, uint32_t c) {
    if (re->code_len >= 16384) return -1;
    if (re->code_len >= re->code_cap) {
        uint32_t ncap = re->code_cap ? re->code_cap * 2 : 16;
        ChReInsn *nc = (ChReInsn *)realloc(re->code, (size_t)ncap * sizeof(ChReInsn));
        if (!nc) return -1;
        re->code = nc;
        re->code_cap = ncap;
    }
    uint32_t idx = re->code_len++;
    re->code[idx].op = (uint8_t)op;
    re->code[idx].pad[0] = re->code[idx].pad[1] = re->code[idx].pad[2] = 0;
    re->code[idx].a = a;
    re->code[idx].b = b;
    re->code[idx].c = c;
    return (int)idx;
}

static int32_t emit_lit_bytes(ChRegex *re, const uint8_t *bytes, uint32_t len, int icase) {
    if (re->lit_len + len > re->lit_cap) {
        uint32_t ncap = re->lit_cap ? re->lit_cap * 2 : 32;
        while (ncap < re->lit_len + len) ncap *= 2;
        uint8_t *np = (uint8_t *)realloc(re->lit_pool, ncap);
        if (!np) return -1;
        re->lit_pool = np;
        re->lit_cap = ncap;
    }
    uint32_t off = re->lit_len;
    for (uint32_t i = 0; i < len; i++) {
        re->lit_pool[off + i] = icase ? ch_re_ascii_lower(bytes[i]) : bytes[i];
    }
    re->lit_len += len;
    return (int32_t)off;
}

static int compile_node(ChRegex *re, const ReParser *p, int32_t id, int dir);

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static int compile_seq_rev(ChRegex *re, const ReParser *p, const ReNode *n) {
    int32_t stack_items[128];
    int32_t *items = stack_items;
    int cnt = 0;
    int cap = 128;
    for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
        if (cnt >= cap) {
            int ncap = cap * 2;
            int32_t *ni = (items == stack_items)
                ? (int32_t *)malloc((size_t)ncap * sizeof(int32_t))
                : (int32_t *)realloc(items, (size_t)ncap * sizeof(int32_t));
            if (!ni) {
                if (items != stack_items) free(items);
                return 0;
            }
            if (items == stack_items) memcpy(ni, stack_items, (size_t)cnt * sizeof(int32_t));
            items = ni;
            cap = ncap;
        }
        items[cnt++] = c;
    }
    int ok = 1;
    for (int i = cnt - 1; i >= 0; i--) {
        if (!compile_node(re, p, items[i], -1)) { ok = 0; break; }
    }
    if (items != stack_items) free(items);
    return ok;
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static int compile_alt_node(ChRegex *re, const ReParser *p, const ReNode *n, int dir) {
    int32_t branches[128];
    int cnt = 0;
    for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
        if (cnt >= 128) return 0;
        branches[cnt++] = c;
    }
    if (cnt == 0) return 1;
    if (cnt == 1) return compile_node(re, p, branches[0], dir);

    uint32_t end_jumps[128];
    for (int i = 0; i < cnt - 1; i++) {
        int split_pc = emit_insn(re, OP_SPLIT, 0, 0, 0);
        if (split_pc < 0) return 0;
        re->code[split_pc].a = re->code_len;
        if (!compile_node(re, p, branches[i], dir)) return 0;
        int jmp_pc = emit_insn(re, OP_JUMP, 0, 0, 0);
        if (jmp_pc < 0) return 0;
        end_jumps[i] = (uint32_t)jmp_pc;
        re->code[split_pc].b = re->code_len;
    }
    if (!compile_node(re, p, branches[cnt - 1], dir)) return 0;
    uint32_t after = re->code_len;
    for (int i = 0; i < cnt - 1; i++) {
        re->code[end_jumps[i]].a = after;
    }
    return 1;
}

static int compile_node(ChRegex *re, const ReParser *p, int32_t id, int dir) {
    const ReNode *n = &p->nodes[id];
    int icase = (n->flags & CH_RE_FLAG_ICASE) != 0;
    int multiline = (n->flags & CH_RE_FLAG_MULTILINE) != 0;
    int dotall = (n->flags & CH_RE_FLAG_DOTALL) != 0;

    switch (n->kind) {
    case NODE_EMPTY:
        return 1;
    case NODE_FAIL:
        return emit_insn(re, OP_FAIL, 0, 0, 0) >= 0;
    case NODE_CHAR: {
        uint32_t ch = (uint32_t)n->val;
        if (ch < 128u && icase && ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z'))) {
            return emit_insn(re, OP_CHAR_ICASE, ch_re_ascii_lower((uint8_t)ch), 0, 0) >= 0;
        }
        return emit_insn(re, OP_CHAR, ch, 0, 0) >= 0;
    }
    case NODE_DOT:
        return emit_insn(re, dotall ? OP_ANY : OP_DOT, 0, 0, 0) >= 0;
    case NODE_CLASS:
        if (mask_is_all(p->masks[n->val].m) && p->masks[n->val].non_ascii_mode == 1) {
            return emit_insn(re, OP_ANY, 0, 0, 0) >= 0;
        }
        return emit_insn(re, OP_CLASS, (uint32_t)n->val, 0, 0) >= 0;
    case NODE_BOL:
        return emit_insn(re, OP_BOL, (uint32_t)multiline, 0, 0) >= 0;
    case NODE_EOL:
        return emit_insn(re, OP_EOL, (uint32_t)multiline, 0, 0) >= 0;
    case NODE_WB:
        return emit_insn(re, OP_WB, 0, 0, 0) >= 0;
    case NODE_NWB:
        return emit_insn(re, OP_NWB, 0, 0, 0) >= 0;
    case NODE_BACKREF:
        return emit_insn(re, OP_BACKREF, (uint32_t)n->val, (uint32_t)icase, (uint32_t)n->greedy) >= 0;
    case NODE_CAPTURE: {
        uint32_t slot = (uint32_t)n->val * 2u;
        if (dir > 0) {
            if (emit_insn(re, OP_SAVE, slot, 0, 0) < 0) return 0;
            if (!compile_node(re, p, n->child, dir)) return 0;
            if (emit_insn(re, OP_SAVE, slot + 1u, 0, 0) < 0) return 0;
        } else {
            if (emit_insn(re, OP_SAVE, slot + 1u, 0, 0) < 0) return 0;
            if (!compile_node(re, p, n->child, dir)) return 0;
            if (emit_insn(re, OP_SAVE, slot, 0, 0) < 0) return 0;
        }
        return 1;
    }
    case NODE_SEQ: {
        if (dir < 0) {
            return compile_seq_rev(re, p, n);
        }
        /* Coalesce runs of adjacent ASCII NODE_CHAR with identical icase into OP_LIT / OP_LIT_ICASE */
        int32_t c = n->child;
        while (c >= 0) {
            if (p->nodes[c].kind == NODE_CHAR && p->nodes[c].val < 128) {
                uint8_t buf[64];
                uint32_t blen = 0;
                int has_alpha = 0;
                int run_icase = (p->nodes[c].flags & CH_RE_FLAG_ICASE) != 0;
                int32_t scan = c;
                while (scan >= 0 && p->nodes[scan].kind == NODE_CHAR && p->nodes[scan].val < 128 &&
                       ((p->nodes[scan].flags & CH_RE_FLAG_ICASE) != 0) == run_icase && blen < 64) {
                    uint8_t ch = (uint8_t)p->nodes[scan].val;
                    if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) has_alpha = 1;
                    buf[blen++] = ch;
                    scan = p->nodes[scan].next;
                }
                if (blen >= 2) {
                    int use_icase = run_icase && has_alpha;
                    int32_t off = emit_lit_bytes(re, buf, blen, use_icase);
                    if (off < 0) return 0;
                    if (emit_insn(re, use_icase ? OP_LIT_ICASE : OP_LIT, (uint32_t)off, blen, 0) < 0) return 0;
                    c = scan;
                    continue;
                }
            }
            if (!compile_node(re, p, c, dir)) return 0;
            c = p->nodes[c].next;
        }
        return 1;
    }
    case NODE_ALT:
        return compile_alt_node(re, p, n, dir);
    case NODE_LOOKAHEAD: {
        int la_pc = emit_insn(re, OP_LOOKAHEAD, 0, (uint32_t)n->val, 0);
        if (la_pc < 0) return 0;
        int skip_pc = emit_insn(re, OP_JUMP, 0, 0, 0);
        if (skip_pc < 0) return 0;
        re->code[la_pc].a = re->code_len;
        if (!compile_node(re, p, n->child, 1)) return 0;
        if (emit_insn(re, OP_LOOK_MATCH, 0, 0, 0) < 0) return 0;
        re->code[skip_pc].a = re->code_len;
        return 1;
    }
    case NODE_LOOKBEHIND: {
        int lb_pc = emit_insn(re, OP_LOOKBEHIND, 0, (uint32_t)n->val, 0);
        if (lb_pc < 0) return 0;
        int skip_pc = emit_insn(re, OP_JUMP, 0, 0, 0);
        if (skip_pc < 0) return 0;
        re->code[lb_pc].a = re->code_len;
        if (!compile_node(re, p, n->child, -1)) return 0;
        if (emit_insn(re, OP_LOOK_MATCH, 0, 0, 0) < 0) return 0;
        re->code[skip_pc].a = re->code_len;
        return 1;
    }
    case NODE_QUANT: {
        const ReNode *ch = &p->nodes[n->child];
        /* Fused single-byte repeat loops (forward mode only; zero per-char backtrack frames) */
        if (dir > 0 && ch->kind == NODE_CLASS) {
            if (mask_is_all(p->masks[ch->val].m) && p->masks[ch->val].non_ascii_mode == 1) {
                return emit_insn(
                    re,
                    n->greedy ? OP_REP_DOT_GREEDY : OP_REP_DOT_LAZY,
                    1u, /* dotall = any byte */
                    n->min_rep,
                    n->max_rep
                ) >= 0;
            }
            return emit_insn(
                re,
                n->greedy ? OP_REP_CLASS_GREEDY : OP_REP_CLASS_LAZY,
                (uint32_t)ch->val,
                n->min_rep,
                n->max_rep
            ) >= 0;
        }
        if (dir > 0 && ch->kind == NODE_DOT) {
            int ch_dotall = (ch->flags & CH_RE_FLAG_DOTALL) != 0;
            return emit_insn(
                re,
                n->greedy ? OP_REP_DOT_GREEDY : OP_REP_DOT_LAZY,
                (uint32_t)ch_dotall,
                n->min_rep,
                n->max_rep
            ) >= 0;
        }
        if (dir > 0 && ch->kind == NODE_CHAR && ch->val < 128) {
            uint8_t byte = (uint8_t)ch->val;
            int ch_icase = (ch->flags & CH_RE_FLAG_ICASE) != 0;
            int use_ic = ch_icase && ((byte >= 'A' && byte <= 'Z') || (byte >= 'a' && byte <= 'z'));
            uint32_t enc = (uint32_t)(use_ic ? ch_re_ascii_lower(byte) : byte) | ((uint32_t)use_ic << 8u);
            return emit_insn(
                re,
                n->greedy ? OP_REP_CHAR_GREEDY : OP_REP_CHAR_LAZY,
                enc,
                n->min_rep,
                n->max_rep
            ) >= 0;
        }

        /* General ECMA-262 quantified sub-expression */
        if (re->num_loops >= CH_RE_MAX_LOOPS) return 0;
        uint32_t lid = (uint32_t)(re->num_loops++);
        if (emit_insn(re, OP_LOOP_INIT, lid, 0, 0) < 0) return 0;
        uint32_t head_pc = re->code_len;
        int step_pc = emit_insn(re, OP_LOOP_STEP, lid | ((uint32_t)n->greedy << 8u), n->min_rep, n->max_rep);
        if (step_pc < 0) return 0;
        if (n->cap_lo > 0) {
            if (emit_insn(re, OP_CLEAR_CAPS, (uint32_t)n->cap_lo, (uint32_t)n->cap_hi, 0) < 0) return 0;
        }
        if (!compile_node(re, p, n->child, dir)) return 0;
        if (emit_insn(re, OP_LOOP_CHECK, lid, head_pc, 0) < 0) return 0;
        uint32_t exit_pc = re->code_len;
        if (exit_pc > 0xFFFFu) return 0;
        re->code[step_pc].a |= (exit_pc << 16u);
        return 1;
    }
    }
    return 0;
}

/* Classify Tier-0 fast paths (pure literal / icase literal / single class+ / lazy delimiter pair) */
static int ast_is_match_all_char(const ReParser *p, int32_t id) {
    if (id < 0) return 0;
    const ReNode *n = &p->nodes[id];
    if (n->kind == NODE_DOT) {
        return (n->flags & CH_RE_FLAG_DOTALL) != 0;
    }
    if (n->kind == NODE_CLASS) {
        const ReMask *rm = &p->masks[n->val];
        return mask_is_all(rm->m) && rm->non_ascii_mode == 1u;
    }
    return 0;
}

static void classify_fast_path(ChRegex *re, const ReParser *p, int32_t root) {
    if (p->has_modifiers || p->has_non_ascii_char || p->has_lookbehind) return;
    if (ast_never_matches(p, root)) {
        re->fast_kind = CH_RE_FAST_NEVER;
        return;
    }
    int icase = (p->flags & CH_RE_FLAG_ICASE) != 0;
    int multiline = (p->flags & CH_RE_FLAG_MULTILINE) != 0;

    /* Check lazy delimiter pair: /d([^]*?)d/, /d([\s\S]*?)d/, /d(.*?)d/s, or non-capturing variant.
     * Linear memchr scan for opening and closing ASCII delimiter d < 128. */
    if (!icase && (p->flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS)) == 0 &&
        p->total_captures <= 1 && p->nodes[root].kind == NODE_SEQ) {
        int32_t parts[4];
        int nparts = 0;
        for (int32_t c = p->nodes[root].child; c >= 0; c = p->nodes[c].next) {
            if (p->nodes[c].kind == NODE_EMPTY) continue;
            if (nparts < 4) parts[nparts] = c;
            nparts++;
        }
        if (nparts == 3 &&
            p->nodes[parts[0]].kind == NODE_CHAR &&
            p->nodes[parts[2]].kind == NODE_CHAR &&
            p->nodes[parts[0]].val == p->nodes[parts[2]].val &&
            p->nodes[parts[0]].val >= 0 && p->nodes[parts[0]].val < 128) {
            int32_t mid = parts[1];
            uint8_t has_cap = 0;
            if (p->nodes[mid].kind == NODE_CAPTURE && p->nodes[mid].val == 1) {
                has_cap = 1;
                mid = p->nodes[mid].child;
            }
            if (mid >= 0 &&
                p->nodes[mid].kind == NODE_QUANT &&
                p->nodes[mid].min_rep == 0 &&
                p->nodes[mid].max_rep == CH_RE_INF &&
                p->nodes[mid].greedy == 0 &&
                ast_is_match_all_char(p, p->nodes[mid].child)) {
                re->fast_kind = CH_RE_FAST_LAZY_PAIR;
                re->fast_pair_delim = (uint8_t)p->nodes[parts[0]].val;
                re->fast_pair_has_cap = has_cap;
                return;
            }
        }
    }

    if (p->total_captures > 0) return;

    /* Check anchored trim alternation: ^[class]*|[class]*$ or ^[class]+|[class]+$ (non-multiline) */
    if (!multiline && p->nodes[root].kind == NODE_ALT) {
        int32_t alts[3];
        int nalts = 0;
        for (int32_t c = p->nodes[root].child; c >= 0; c = p->nodes[c].next) {
            if (p->nodes[c].kind == NODE_EMPTY) continue;
            if (nalts < 3) alts[nalts] = c;
            nalts++;
        }
        if (nalts == 2 && p->nodes[alts[0]].kind == NODE_SEQ && p->nodes[alts[1]].kind == NODE_SEQ) {
            int32_t b0[3], b1[3];
            int n0 = 0, n1 = 0;
            for (int32_t c = p->nodes[alts[0]].child; c >= 0; c = p->nodes[c].next) {
                if (p->nodes[c].kind == NODE_EMPTY) continue;
                if (n0 < 3) b0[n0] = c;
                n0++;
            }
            for (int32_t c = p->nodes[alts[1]].child; c >= 0; c = p->nodes[c].next) {
                if (p->nodes[c].kind == NODE_EMPTY) continue;
                if (n1 < 3) b1[n1] = c;
                n1++;
            }
            if (n0 == 2 && n1 == 2 &&
                p->nodes[b0[0]].kind == NODE_BOL &&
                p->nodes[b0[1]].kind == NODE_QUANT &&
                p->nodes[b1[0]].kind == NODE_QUANT &&
                p->nodes[b1[1]].kind == NODE_EOL) {
                const ReNode *q0 = &p->nodes[b0[1]];
                const ReNode *q1 = &p->nodes[b1[0]];
                if (q0->greedy && q1->greedy &&
                    q0->min_rep <= 1u && q0->min_rep == q1->min_rep &&
                    q0->max_rep == CH_RE_INF && q1->max_rep == CH_RE_INF &&
                    q0->child >= 0 && q1->child >= 0 &&
                    p->nodes[q0->child].kind == NODE_CLASS &&
                    p->nodes[q1->child].kind == NODE_CLASS) {
                    int32_t m0 = p->nodes[q0->child].val;
                    int32_t m1 = p->nodes[q1->child].val;
                    if (p->masks[m0].m[0] == p->masks[m1].m[0] &&
                        p->masks[m0].m[1] == p->masks[m1].m[1] &&
                        p->masks[m0].non_ascii_mode == p->masks[m1].non_ascii_mode) {
                        re->fast_kind = CH_RE_FAST_TRIM;
                        re->fast_class_idx = (uint32_t)m0;
                        re->fast_class_min = q0->min_rep;
                        re->fast_class_max = CH_RE_INF;
                        return;
                    }
                }
            }
        }
    }

    /* Check single class or class+ (e.g. /\s+/g, /\W/g, /[<>]/g, /[+, ]/) */
    if (p->nodes[root].kind == NODE_CLASS) {
        re->fast_kind = CH_RE_FAST_CLASS_PLUS;
        re->fast_class_idx = (uint32_t)p->nodes[root].val;
        re->fast_class_min = 1;
        re->fast_class_max = 1;
        return;
    }
    if (p->nodes[root].kind == NODE_QUANT && p->nodes[root].greedy &&
        p->nodes[root].min_rep >= 1 && p->nodes[p->nodes[root].child].kind == NODE_CLASS) {
        re->fast_kind = CH_RE_FAST_CLASS_PLUS;
        re->fast_class_idx = (uint32_t)p->nodes[p->nodes[root].child].val;
        re->fast_class_min = p->nodes[root].min_rep;
        re->fast_class_max = p->nodes[root].max_rep;
        return;
    }

    /* Check word-bounded maximal word run: /\b\w+\b/ (or /\b\w{k,}\b/).
     * Any maximal run of ASCII word chars [0-9A-Za-z_] is automatically bounded by \b on both ends. */
    if (p->nodes[root].kind == NODE_SEQ) {
        int32_t parts[4];
        int nparts = 0;
        for (int32_t c = p->nodes[root].child; c >= 0; c = p->nodes[c].next) {
            if (p->nodes[c].kind == NODE_EMPTY) continue;
            if (nparts < 4) parts[nparts] = c;
            nparts++;
        }
        if (nparts == 3 &&
            p->nodes[parts[0]].kind == NODE_WB &&
            p->nodes[parts[1]].kind == NODE_QUANT &&
            p->nodes[parts[2]].kind == NODE_WB) {
            const ReNode *q = &p->nodes[parts[1]];
            if (q->greedy && q->min_rep >= 1u && q->max_rep == CH_RE_INF &&
                q->child >= 0 && p->nodes[q->child].kind == NODE_CLASS) {
                uint64_t wm[2] = {0, 0};
                mask_add_word(wm);
                const ReMask *cm = &p->masks[p->nodes[q->child].val];
                if (cm->m[0] == wm[0] && cm->m[1] == wm[1]) {
                    re->fast_kind = CH_RE_FAST_CLASS_PLUS;
                    re->fast_class_idx = (uint32_t)p->nodes[q->child].val;
                    re->fast_class_min = q->min_rep;
                    re->fast_class_max = CH_RE_INF;
                    re->fast_wb_start = 1;
                    re->fast_wb_end = 1;
                    return;
                }
            }
        }
    }

    /* Check literal with optional ^, $, \b around it */
    uint8_t buf[64];
    uint32_t blen = 0;
    uint8_t has_bol = 0, has_eol = 0, has_wb_s = 0, has_wb_e = 0;
    int has_alpha = 0;

    if (p->nodes[root].kind == NODE_CHAR) {
        uint8_t ch = (uint8_t)p->nodes[root].val;
        if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) has_alpha = 1;
        buf[blen++] = ch;
    } else if (p->nodes[root].kind == NODE_SEQ) {
        int stage = 0; /* 0 = leading anchors, 1 = chars, 2 = trailing anchors */
        for (int32_t c = p->nodes[root].child; c >= 0; c = p->nodes[c].next) {
            ReNodeKind k = p->nodes[c].kind;
            if (k == NODE_EMPTY) continue;
            if (stage == 0 && (k == NODE_BOL || k == NODE_WB)) {
                if (k == NODE_BOL) { if (multiline) return; has_bol = 1; }
                else has_wb_s = 1;
                continue;
            }
            if (k == NODE_CHAR && stage <= 1 && blen < 64) {
                stage = 1;
                uint8_t ch = (uint8_t)p->nodes[c].val;
                if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) has_alpha = 1;
                buf[blen++] = ch;
                continue;
            }
            if (stage >= 1 && (k == NODE_EOL || k == NODE_WB)) {
                stage = 2;
                if (k == NODE_EOL) { if (multiline) return; has_eol = 1; }
                else has_wb_e = 1;
                continue;
            }
            return;
        }
    } else {
        return;
    }
    if (blen == 0) return;
    int use_ic = icase && has_alpha;
    int32_t off = emit_lit_bytes(re, buf, blen, use_ic);
    if (off < 0) return;
    re->fast_kind = use_ic ? CH_RE_FAST_LITERAL_ICASE : CH_RE_FAST_LITERAL;
    re->fast_lit_off = (uint32_t)off;
    re->fast_lit_len = blen;
    re->fast_bol = has_bol;
    re->fast_eol = has_eol;
    re->fast_wb_start = has_wb_s;
    re->fast_wb_end = has_wb_e;
}

/* ============================================================================
 * Linear Patterns (Tier 0)
 * ============================================================================ */

enum { CH_RE_EDGE_NONE = 0, CH_RE_EDGE_WORD, CH_RE_EDGE_NOT_WORD };

static inline int linear_sets_overlap(const ChReLinearStep *a, const ChReLinearStep *b) {
    return ((a->set[0] & b->set[0]) | (a->set[1] & b->set[1])) != 0;
}

/* The set of a node that matches one character. Returns 0 for other nodes. */
static int linear_char_set(const ReParser *p, const ReNode *n, uint64_t set[2], uint8_t *asciiOnly) {
    set[0] = set[1] = 0;
    switch (n->kind) {
    case NODE_CHAR:
        if (n->val < 0 || n->val >= 128) return 0;
        mask_add_char(set, (uint32_t)n->val, (n->flags & CH_RE_FLAG_ICASE) != 0);
        return 1;
    case NODE_DOT:
        mask_add_dot(set, (n->flags & CH_RE_FLAG_DOTALL) != 0);
        *asciiOnly = 0;
        return 1;
    case NODE_CLASS:
        set[0] = p->masks[n->val].m[0];
        set[1] = p->masks[n->val].m[1];
        if (p->masks[n->val].non_ascii_mode != 0) *asciiOnly = 0;
        return 1;
    default:
        return 0;
    }
}

/* Adds the steps of a node. `lazy` has one bit for each step with a lazy loop. Returns 0 when the pattern is
 * not a sequence of steps. */
static int linear_add(ChReLinear *l, uint32_t *lazy, const ReParser *p, int32_t id) {
    const ReNode *n = &p->nodes[id];
    switch (n->kind) {
    case NODE_EMPTY:
        return 1;
    case NODE_SEQ:
        for (int32_t c = n->child; c >= 0; c = p->nodes[c].next) {
            if (!linear_add(l, lazy, p, c)) return 0;
        }
        return 1;
    case NODE_CAPTURE:
        if (n->val < 1 || n->val > CH_RE_LINEAR_CAPTURES) return 0;
        l->first[n->val - 1] = l->count;
        if (!linear_add(l, lazy, p, n->child)) return 0;
        l->last[n->val - 1] = l->count;
        return 1;
    case NODE_BOL:
        if ((n->flags & CH_RE_FLAG_MULTILINE) != 0 || l->count != 0 || l->edge[0] != CH_RE_EDGE_NONE) return 0;
        l->bol = 1;
        return 1;
    case NODE_EOL:
        if ((n->flags & CH_RE_FLAG_MULTILINE) != 0) return 0;
        l->eol = 1;
        return 1;
    case NODE_WB:
    case NODE_NWB:
        if (l->eol || l->edge[l->count] != CH_RE_EDGE_NONE) return 0;
        l->edge[l->count] = n->kind == NODE_WB ? CH_RE_EDGE_WORD : CH_RE_EDGE_NOT_WORD;
        return 1;
    default:
        break;
    }
    if (l->eol || l->count == CH_RE_LINEAR_STEPS) return 0;
    ChReLinearStep *step = &l->steps[l->count];
    step->min = 1;
    step->max = 1;
    if (n->kind == NODE_QUANT) {
        step->min = n->min_rep;
        step->max = n->max_rep;
        if (!n->greedy && n->min_rep != n->max_rep) *lazy |= 1u << l->count;
        if (n->child < 0) return 0;
        n = &p->nodes[n->child];
    }
    if (!linear_char_set(p, n, step->set, &l->ascii_only)) return 0;
    if ((step->set[0] | step->set[1]) == 0) return 0;
    l->count++;
    return 1;
}

/* A shorter match of loop `i` never lets the steps after it match. */
static int linear_loop_is_exact(const ChReLinear *l, uint32_t i) {
    const ChReLinearStep *loop = &l->steps[i];
    int canFail = l->eol;
    for (uint32_t j = i + 1; j <= l->count; j++) {
        if (l->edge[j] != CH_RE_EDGE_NONE || (j < l->count && l->steps[j].min > 0)) canFail = 1;
    }
    if (!canFail) return 1;
    for (uint32_t j = i + 1; j < l->count; j++) {
        if (linear_sets_overlap(loop, &l->steps[j])) return 0;
        if (l->steps[j].min > 0) return 1;
    }
    if (l->eol) return 1;
    /* Only `\b` and `\B` follow. No place between two characters of the loop is a word edge when all its
     * characters are word characters, or none is. The place before its first character can be an edge. */
    if (loop->min == 0) return 0;
    uint64_t word[2] = {0, 0};
    mask_add_word(word);
    const int allWord = ((loop->set[0] & ~word[0]) | (loop->set[1] & ~word[1])) == 0;
    const int noWord = ((loop->set[0] & word[0]) | (loop->set[1] & word[1])) == 0;
    if (!allWord && !noWord) return 0;
    for (uint32_t j = i + 1; j <= l->count; j++) {
        if (l->edge[j] == CH_RE_EDGE_NOT_WORD) return 0;
    }
    return 1;
}

/* Fills `out` when the pattern is linear. */
static int linear_compile(ChReLinear *out, const ReParser *p, int32_t root) {
    if (p->has_modifiers || p->has_non_ascii_char || p->has_lookbehind) return 0;
    if (p->total_captures > CH_RE_LINEAR_CAPTURES) return 0;
    ChReLinear l;
    memset(&l, 0, sizeof(l));
    l.ascii_only = 1;
    memset(l.first, 0xFF, sizeof(l.first));
    uint32_t lazy = 0;
    if (!linear_add(&l, &lazy, p, root) || l.count == 0) return 0;
    /* A group with the count {0} has no steps, and its capture is undefined. */
    for (int32_t c = 0; c < p->total_captures; c++) {
        if (l.first[c] == 0xFF) return 0;
    }
    /* The DFA reports "always matches" for these patterns (`ch_re_inline_fast_info`). */
    if (p->nodes[root].can_empty && !l.eol) return 0;

    for (uint32_t i = 0; i < l.count; i++) {
        ChReLinearStep *step = &l.steps[i];
        if ((lazy & (1u << i)) == 0) continue;
        if (i + 1u == l.count) {
            /* The last lazy loop stops as soon as possible, or it must reach the end of the text. */
            if (l.edge[l.count] != CH_RE_EDGE_NONE) return 0;
            if (!l.eol) step->max = step->min;
            continue;
        }
        const ChReLinearStep *next = &l.steps[i + 1u];
        if (next->min == 0) return 0;
        if (!linear_sets_overlap(step, next)) continue;
        /* `.*?x` at the end: the loop stops at the first `x`. */
        if (i + 2u != l.count || step->min != 0 || next->max != 1 || l.eol ||
            l.edge[i + 1u] != CH_RE_EDGE_NONE || l.edge[i + 2u] != CH_RE_EDGE_NONE) {
            return 0;
        }
        step->set[0] &= ~next->set[0];
        step->set[1] &= ~next->set[1];
    }
    for (uint32_t i = 0; i < l.count; i++) {
        if (l.steps[i].min != l.steps[i].max && !linear_loop_is_exact(&l, i)) return 0;
    }

    /* The same rule in the other direction, for all steps but the first: it takes as many characters as
     * possible, which gives the first start of a match. */
    l.backward = l.eol && !l.bol && l.edge[0] == CH_RE_EDGE_NONE;
    for (uint32_t i = 1; l.backward && i < l.count; i++) {
        if (l.steps[i].min == l.steps[i].max) continue;
        uint32_t j = i;
        while (j-- > 0) {
            if (linear_sets_overlap(&l.steps[i], &l.steps[j])) l.backward = 0;
            if (l.steps[j].min > 0) break;
            /* A match can start inside the loop when all steps before it are optional. It is a longer
             * match that decides the start, but `\b` or `\B` can refuse the longer match. */
            if (l.edge[j + 1u] != CH_RE_EDGE_NONE) l.backward = 0;
        }
    }
    *out = l;
    return 1;
}

static inline int linear_edge_matches(uint8_t edge, const uint8_t *s, size_t len, size_t pos) {
    const int before = pos > 0 && ch_re_is_word(s[pos - 1u]);
    const int after = pos < len && ch_re_is_word(s[pos]);
    return (before != after) == (edge == CH_RE_EDGE_WORD);
}

/* Matches all steps from `pos`. marks[i] is the start of step i, and marks[count] the end of the match.
 * After a failure, `*retry` is the next start that can match. */
static inline int linear_match_at(
    const ChReLinear *l, const uint8_t *s, size_t len, size_t pos, uint32_t *marks, size_t *retry
) {
    const size_t start = pos;
    size_t next = pos + 1u;
    const uint32_t count = l->count;
    for (uint32_t i = 0; i < count; i++) {
        const ChReLinearStep *step = &l->steps[i];
        marks[i] = (uint32_t)pos;
        if (__builtin_expect(l->edge[i] != CH_RE_EDGE_NONE, 0) && !linear_edge_matches(l->edge[i], s, len, pos)) {
            goto fail;
        }
        if (step->max == 1u) {
            if (pos < len && mask_test(step->set, s[pos])) pos++;
            else if (step->min != 0) goto fail;
            continue;
        }
        const size_t limit = step->max < len - pos ? pos + step->max : len;
        const size_t end = ch_re_skip_mask(step->set, s, limit, pos);
        /* Each start inside an unlimited first loop gives the same end of the loop, and fails there too. */
        if (i == 0 && step->max == CH_RE_INF && end > next) next = end;
        if (end - pos < step->min) goto fail;
        pos = end;
    }
    if (__builtin_expect(l->edge[count] != CH_RE_EDGE_NONE, 0) && !linear_edge_matches(l->edge[count], s, len, pos)) {
        goto fail;
    }
    if (l->eol && pos != len) goto fail;
    marks[count] = (uint32_t)pos;
    return 1;
fail:
    *retry = next > start ? next : start + 1u;
    return 0;
}

/* The search for a pattern that ends with `$`, from the end of the text to its start. */
static inline int linear_match_from_end(
    const ChReLinear *l, const uint8_t *s, size_t len, size_t start_pos, uint32_t *marks
) {
    size_t pos = len;
    marks[l->count] = (uint32_t)len;
    for (uint32_t i = l->count; i-- > 0;) {
        const ChReLinearStep *step = &l->steps[i];
        if (__builtin_expect(l->edge[i + 1u] != CH_RE_EDGE_NONE, 0) &&
            !linear_edge_matches(l->edge[i + 1u], s, len, pos)) {
            return 0;
        }
        const size_t limit = step->max < pos - start_pos ? pos - step->max : start_pos;
        const size_t end = pos;
        while (pos > limit && mask_test(step->set, s[pos - 1u])) pos--;
        if (end - pos < step->min) return 0;
        marks[i] = (uint32_t)pos;
    }
    return 1;
}

/* The next start that can match: a character of `first_mask`. Returns `len` when there is none. */
static inline size_t linear_next_start(const ChRegex *re, const uint8_t *s, size_t len, size_t pos) {
    if (re->first_single_byte < 0) return ch_re_find_mask(re->first_mask, s, len, pos);
    const uint8_t byte = (uint8_t)re->first_single_byte;
    if (len - pos > 32u) {
        const uint8_t *hit = (const uint8_t *)memchr(s + pos, byte, len - pos);
        return hit ? (size_t)(hit - s) : len;
    }
    while (pos < len && s[pos] != byte) pos++;
    return pos;
}

/* Runs a linear pattern on ASCII text (or on WTF-8 text when `ascii_only` is set). */
static int32_t ch_re_exec_linear(
    const ChRegex *re,
    const uint8_t *s,
    size_t len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len
) {
    const ChReLinear *l = re->linear;
    uint32_t marks[CH_RE_LINEAR_STEPS + 1];
    size_t retry = 0;
    if (l->backward) {
        if (!linear_match_from_end(l, s, len, start_pos, marks)) return 0;
        if (sticky && marks[0] != start_pos) return 0;
    } else if (l->bol || sticky) {
        if (l->bol && start_pos != 0) return 0;
        if (!linear_match_at(l, s, len, start_pos, marks, &retry)) return 0;
    } else {
        size_t pos = start_pos;
        for (;;) {
            if (re->has_first_mask) {
                pos = linear_next_start(re, s, len, pos);
                if (pos >= len) return 0;
            } else if (pos > len) {
                return 0;
            }
            if (linear_match_at(l, s, len, pos, marks, &retry)) break;
            pos = retry;
        }
    }
    if (out_caps && out_caps_len >= 2) {
        out_caps[0] = (int32_t)marks[0];
        out_caps[1] = (int32_t)marks[l->count];
        for (int32_t c = 1; c < re->num_captures && c * 2 + 1 < out_caps_len; c++) {
            out_caps[c * 2] = (int32_t)marks[l->first[c - 1]];
            out_caps[c * 2 + 1] = (int32_t)marks[l->last[c - 1]];
        }
    }
    return 1;
}

/* Partition ASCII [0..127] into equivalence classes so structurally identical short subjects
 * share cached match spans/captures without losing exact literal, boundary, or class semantics. */
static void build_alphabet(ChRegex *re, const ReParser *p) {
    if (re->fast_kind != CH_RE_FAST_NONE || re->linear) return;
    if ((re->flags & CH_RE_FLAG_ICASE) != 0) return;
    if (p->has_modifiers || p->has_non_ascii_char || p->has_lookbehind) return;
    if (re->num_captures > 12 || re->code_len < 8 || re->code_len > 1024 || re->mask_count > 64) return;

    uint8_t fixed[128];
    memset(fixed, 0, sizeof(fixed));
    fixed[(uint8_t)'\n'] = 1;
    fixed[(uint8_t)'\r'] = 1;
    if (re->first_single_byte >= 0 && re->first_single_byte < 128) {
        fixed[re->first_single_byte] = 1;
    }
    for (uint8_t i = 0; i < re->req_lit_len; i++) {
        if (re->req_lit[i] < 128) fixed[re->req_lit[i]] = 1;
    }
    for (uint32_t i = 0; i < re->code_len; i++) {
        const ChReInsn *ins = &re->code[i];
        switch ((ChReOp)ins->op) {
        case OP_BACKREF:
        case OP_CHAR_ICASE:
        case OP_LIT_ICASE:
            return;
        case OP_CHAR:
            if (ins->a < 128u) fixed[ins->a] = 1;
            break;
        case OP_LIT:
            for (uint32_t k = 0; k < ins->b; k++) {
                uint8_t b = re->lit_pool[ins->a + k];
                if (b < 128u) fixed[b] = 1;
            }
            break;
        case OP_REP_CHAR_GREEDY:
        case OP_REP_CHAR_LAZY:
            if ((ins->a >> 8) != 0u) return;
            if ((ins->a & 0xFFu) < 128u) fixed[ins->a & 0xFFu] = 1;
            break;
        default:
            break;
        }
    }

    uint64_t groups[128][2];
    groups[0][0] = UINT64_MAX;
    groups[0][1] = UINT64_MAX;
    int gcount = 1;

    /* Refine equivalence classes by built-in character classes, first_mask, and every pattern class. */
    uint64_t builtin_masks[3][2];
    mask_clear(builtin_masks[0]); mask_add_digit(builtin_masks[0]);
    mask_clear(builtin_masks[1]); mask_add_word(builtin_masks[1]);
    mask_clear(builtin_masks[2]); mask_add_space(builtin_masks[2]);

    for (int m_idx = 0; m_idx < 3 + (re->has_first_mask ? 1 : 0) + re->mask_count; m_idx++) {
        uint64_t m0, m1;
        if (m_idx < 3) {
            m0 = builtin_masks[m_idx][0];
            m1 = builtin_masks[m_idx][1];
        } else if (re->has_first_mask && m_idx == 3) {
            m0 = re->first_mask[0];
            m1 = re->first_mask[1];
        } else {
            int ci = m_idx - 3 - (re->has_first_mask ? 1 : 0);
            m0 = re->masks[ci].m[0];
            m1 = re->masks[ci].m[1];
        }
        int existing = gcount;
        for (int g = 0; g < existing; g++) {
            uint64_t p0 = groups[g][0] & m0;
            uint64_t p1 = groups[g][1] & m1;
            if ((p0 | p1) != 0ULL && (p0 != groups[g][0] || p1 != groups[g][1])) {
                groups[g][0] ^= p0;
                groups[g][1] ^= p1;
                groups[gcount][0] = p0;
                groups[gcount][1] = p1;
                gcount++;
            }
        }
    }

    uint8_t sym[128];
    for (int i = 0; i < 128; i++) sym[i] = (uint8_t)i;
    int collapsed_any = 0;
    for (int g = 0; g < gcount; g++) {
        int first = -1;
        for (int word = 0; word < 2; word++) {
            uint64_t bits = groups[g][word];
            while (bits != 0ULL) {
                int b = word * 64 + __builtin_ctzll(bits);
                bits &= bits - 1ULL;
                if (!fixed[b]) {
                    if (first < 0) first = b;
                    else {
                        sym[b] = (uint8_t)first;
                        collapsed_any = 1;
                    }
                }
            }
        }
    }
    if (!collapsed_any) return;
    uint8_t *tbl = (uint8_t *)malloc(256u);
    if (!tbl) return;
    memcpy(tbl, sym, 128u);
    for (int i = 128; i < 256; i++) tbl[i] = (uint8_t)i;
    re->alphabet = tbl;
}

static _Atomic uint64_t g_ch_re_next_id = 0;

static int emit_program(ChRegex *re, const ReParser *p, int32_t root) {
    return emit_insn(re, OP_SAVE, 0, 0, 0) >= 0 &&
        compile_node(re, p, root, 1) &&
        emit_insn(re, OP_SAVE, 1, 0, 0) >= 0 &&
        emit_insn(re, OP_MATCH, 0, 0, 0) >= 0;
}

/* The program that ch_re_exec_utf16 runs for a pattern with classes such as [\u0080-\uffff] or
 * [^\ud800-\udfff]. ICU cannot do this: it reads a surrogate pair as one character, and without the flag
 * u a pattern reads each code unit. Returns NULL when the pattern needs ICU.
 * @ref LLP 0001#regexp-tiers -- the wide program tests code units, not code points */
static ChRegex *compile_wide(const uint8_t *pattern, size_t pattern_len, uint8_t flags) {
    ReParser p;
    memset(&p, 0, sizeof(p));
    p.pat = pattern;
    p.len = pattern_len;
    p.flags = flags;
    p.wide = 1;
    ChRegex *re = NULL;
    const int32_t root = parser_prescan(&p) ? parser_parse_alt(&p, 0) : -1;
    if (!p.failed && root >= 0 && p.pos == p.len && !p.has_non_ascii_fail) {
        ast_analyze(&p, root);
        re = (ChRegex *)calloc(1, sizeof(ChRegex));
    }
    if (re) {
        re->flags = flags;
        re->num_captures = p.total_captures + 1;
        re->first_single_byte = -1;
        re->utf16_safe = 1;
        if (!p.has_modifiers && ast_starts_with_bol(&p, root)) {
            if (flags & CH_RE_FLAG_MULTILINE) re->anchored_line_start = 1;
            else re->anchored_start = 1;
        }
        const int ok = emit_program(re, &p, root);
        re->masks = p.masks;
        re->mask_count = p.mask_count;
        p.masks = NULL;
        p.mask_count = 0;
        if (!ok) {
            ch_re_free(re);
            re = NULL;
        }
    }
    free(p.nodes);
    free_masks(p.masks, p.mask_count);
    return re;
}

ChRegex *ch_re_compile(const uint8_t *pattern, size_t pattern_len, uint8_t flags) {
    if (!pattern && pattern_len > 0) return NULL;
    ReParser p;
    memset(&p, 0, sizeof(p));
    p.pat = pattern;
    p.len = pattern_len;
    p.flags = flags;

    if (!parser_prescan(&p)) return NULL;

    int32_t root = parser_parse_alt(&p, 0);
    if (p.failed || root < 0 || p.pos != p.len) {
        free(p.nodes);
        free(p.masks);
        return NULL;
    }
    ast_analyze(&p, root);

    ChRegex *re = (ChRegex *)calloc(1, sizeof(ChRegex));
    if (!re) {
        free(p.nodes);
        free(p.masks);
        return NULL;
    }
    re->id = atomic_fetch_add_explicit(&g_ch_re_next_id, 1ULL, memory_order_relaxed) + 1ULL;
    re->flags = flags;
    re->num_captures = p.total_captures + 1;
    re->first_single_byte = -1;

    /* Copy class masks */
    int utf16_ok = !p.has_non_ascii_fail && ((flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS)) == 0);
    if (p.mask_count > 0) {
        re->masks = (ReMask *)malloc((size_t)p.mask_count * sizeof(ReMask));
        if (!re->masks) { ch_re_free(re); free(p.nodes); free(p.masks); return NULL; }
        memcpy(re->masks, p.masks, (size_t)p.mask_count * sizeof(ReMask));
        re->mask_count = p.mask_count;
        for (int32_t i = 0; i < p.mask_count; i++) {
            if (p.masks[i].non_ascii_mode == RE_NA_COMPLEX) utf16_ok = 0;
        }
    }
    if (!utf16_ok && (flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS)) == 0) {
        re->wide = compile_wide(pattern, pattern_len, flags);
    }
    re->utf16_safe = (utf16_ok || re->wide) ? 1u : 0u;
    re->utf8_safe = (utf16_ok && !p.has_non_ascii_char && !p.has_lookbehind) ? 1u : 0u;

    /* Static pre-filters */
    if (!p.has_modifiers && !p.has_non_ascii_char) {
        int starts_bol = ast_starts_with_bol(&p, root);
        if (starts_bol) {
            if (flags & CH_RE_FLAG_MULTILINE) re->anchored_line_start = 1;
            else re->anchored_start = 1;
        }

        uint64_t fm[2] = {0, 0};
        int fm_can_empty = ast_first_mask(&p, root, fm);
        if (!fm_can_empty && !mask_is_all(fm)) {
            re->has_first_mask = 1;
            re->first_mask[0] = fm[0];
            re->first_mask[1] = fm[1];
            re->first_single_byte = mask_single_byte(fm);
        }

        uint8_t rlit[32];
        uint8_t rlen = 0, rpre = 0;
        ast_extract_req_lit(&p, root, rlit, &rlen, &rpre);
        if (rlen >= 2) {
            int ic = (flags & CH_RE_FLAG_ICASE) != 0;
            int any_alpha = 0;
            for (uint8_t i = 0; i < rlen; i++) {
                if ((rlit[i] >= 'A' && rlit[i] <= 'Z') || (rlit[i] >= 'a' && rlit[i] <= 'z')) any_alpha = 1;
            }
            re->req_lit_icase = (ic && any_alpha) ? 1u : 0u;
            re->req_lit_len = rlen;
            re->req_is_prefix = rpre;
            for (uint8_t i = 0; i < rlen; i++) {
                re->req_lit[i] = re->req_lit_icase ? ch_re_ascii_lower(rlit[i]) : rlit[i];
            }
        }
    }

    /* Tier 0 fast-path classification */
    classify_fast_path(re, &p, root);
    if (re->fast_kind == CH_RE_FAST_NONE) {
        ChReLinear linear;
        if (linear_compile(&linear, &p, root)) {
            re->linear = (ChReLinear *)malloc(sizeof(ChReLinear));
            if (re->linear) *re->linear = linear;
        }
    }

    /* Tier 1 DFA, with Tier 1b bit-parallel Glushkov NFA fallback (when Tier 0 didn't specialize it) */
    if (re->fast_kind == CH_RE_FAST_NONE && !re->linear && !p.has_modifiers && !p.has_non_ascii_char &&
        !p.has_lookbehind) {
        re->dfa = dfa_build(&p, root);
        if (!re->dfa) {
            re->bit_nfa = bit_nfa_build(&p, root);
        }
    }

    /* Tier 2 bytecode program */
    if (!emit_program(re, &p, root)) {
        ch_re_free(re);
        free(p.nodes);
        free(p.masks);
        return NULL;
    }

    build_alphabet(re, &p);

    free(p.nodes);
    free(p.masks);
    return re;
}

void ch_re_free(ChRegex *re) {
    if (!re) return;
    free(re->linear);
    free(re->dfa);
    free(re->bit_nfa);
    free(re->alphabet);
    free(re->code);
    free_masks(re->masks, re->mask_count);
    ch_re_free(re->wide);
    free(re->lit_pool);
    free(re);
}

int32_t ch_re_capture_count(const ChRegex *re) {
    return re ? re->num_captures : 1;
}

/* The value of `count` hexadecimal digits at `p`, or -1. */
static int32_t re_scan_hex(const uint8_t *p, const uint8_t *end, int count) {
    if (end - p < count) return -1;
    int32_t value = 0;
    for (int i = 0; i < count; i++) {
        const uint8_t c = p[i];
        int digit;
        if (c >= '0' && c <= '9') digit = c - '0';
        else if ((c | 0x20) >= 'a' && (c | 0x20) <= 'f') digit = (c | 0x20) - 'a' + 10;
        else return -1;
        value = value * 16 + digit;
    }
    return value;
}

#define RE_SCAN_SET (-2)

/* Reads the escape after a backslash at `*pp`. Returns the character, RE_SCAN_SET for \d \w \s, or -1 for an
 * escape that the scan does not know. */
static int32_t re_scan_escape(const uint8_t **pp, const uint8_t *end) {
    const uint8_t *p = *pp;
    if (p == end) return -1;
    const uint8_t c = *p++;
    int32_t value;
    switch (c) {
    case 'd': case 'D': case 'w': case 'W': case 's': case 'S': value = RE_SCAN_SET; break;
    case 't': value = 0x09; break;
    case 'n': value = 0x0A; break;
    case 'v': value = 0x0B; break;
    case 'f': value = 0x0C; break;
    case 'r': value = 0x0D; break;
    case 'x': value = re_scan_hex(p, end, 2); if (value >= 0) p += 2; break;
    case 'u': value = re_scan_hex(p, end, 4); if (value >= 0) p += 4; break;
    default:
        /* Punctuation is the character itself. Digits and the other letters have more rules. */
        if (c < 0x21 || c > 0x7E || (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_') return -1;
        value = c;
        break;
    }
    if (value != -1) *pp = p;
    return value;
}

/* @ref LLP 0001#regexp-tiers -- -1 is always correct; a wrong number hides a SyntaxError */
int32_t ch_re_scan_simple(const uint8_t *pattern, size_t pattern_len, uint8_t flags) {
    if (pattern_len > 256 || (flags & (CH_RE_FLAG_UNICODE | CH_RE_FLAG_UNICODE_SETS))) return -1;
    const uint8_t *p = pattern, *const end = pattern + pattern_len;
    uint64_t lookaheads = 0; /* one bit for each open group, the innermost group is bit 0 */
    int depth = 0, repeats = 0;
    int32_t captures = 0;
    int atom = 0; /* the last item can have a quantifier */
    while (p < end) {
        const uint8_t c = *p++;
        switch (c) {
        case '^': case '$': case '|':
            atom = 0;
            break;
        case '(':
            if (++depth > 63) return -1;
            lookaheads <<= 1;
            if (p < end && *p == '?') {
                if (end - p < 2) return -1;
                if (p[1] == '=' || p[1] == '!') lookaheads |= 1;
                else if (p[1] != ':') return -1;
                p += 2;
            } else if (++captures >= CH_RE_MAX_CAPTURES) {
                return -1;
            }
            atom = 0;
            break;
        case ')':
            if (depth-- == 0) return -1;
            atom = !(lookaheads & 1);
            lookaheads >>= 1;
            break;
        case '{': {
            int32_t bounds[2] = {0, -1};
            int count = 0;
            for (;;) {
                const uint8_t *digits = p;
                int32_t value = 0;
                while (p < end && *p >= '0' && *p <= '9' && p - digits < 3) value = value * 10 + (*p++ - '0');
                if (p == end) return -1;
                if (p > digits) bounds[count] = value;
                else if (count == 0 || *p != '}') return -1;
                if (*p == '}') break;
                if (*p != ',' || count == 1) return -1;
                p++;
                count = 1;
            }
            p++;
            if (count == 1 && bounds[1] >= 0 && bounds[1] < bounds[0]) return -1;
            /* Nested large counts can be too large for an engine. */
            if ((bounds[0] > 16 || bounds[1] > 16) && ++repeats > 1) return -1;
        }
            /* fall through */
        case '*': case '+': case '?':
            if (!atom) return -1;
            if (p < end && *p == '?') p++;
            atom = 0;
            break;
        case '[': {
            if (p < end && *p == '^') p++;
            int32_t previous = -1, start = -1; /* `start` is the first character of an open range */
            for (;;) {
                if (p == end) return -1;
                int32_t value = *p++;
                if (value == ']') break;
                if (value >= 0x80) return -1;
                if (value == '-' && previous != -1 && start == -1 && p < end && *p != ']') {
                    if (previous == RE_SCAN_SET) return -1;
                    start = previous;
                    continue;
                }
                if (value == '\\') {
                    if (p < end && *p == 'b') { p++; value = 0x08; }
                    else value = re_scan_escape(&p, end);
                    if (value == -1) return -1;
                }
                if (start != -1) {
                    if (value < start) return -1; /* also for RE_SCAN_SET */
                    start = -1;
                    previous = -1;
                } else {
                    previous = value;
                }
            }
            atom = 1;
            break;
        }
        case '\\':
            if (p < end && (*p == 'b' || *p == 'B')) { p++; atom = 0; break; }
            if (re_scan_escape(&p, end) == -1) return -1;
            atom = 1;
            break;
        case ']': case '}':
            return -1;
        default:
            if (c >= 0x80) return -1;
            atom = 1;
            break;
        }
    }
    return depth == 0 ? captures : -1;
}

void ch_re_inline_fast_info(
    const ChRegex *re,
    uint8_t *out_kind,
    uint8_t *out_lit_len,
    uint8_t out_lit[6]
) {
    *out_kind = CH_RE_INLINE_GENERAL;
    *out_lit_len = 0u;
    memset(out_lit, 0, 6);
    if (!re) return;
    if (re->fast_kind == CH_RE_FAST_NONE) {
        if ((re->dfa && dfa_bit_test(re->dfa->accept, 0) && !re->dfa->anchored_start) ||
            (re->bit_nfa && re->bit_nfa->can_empty && !re->bit_nfa->anchored_start)) {
            *out_kind = CH_RE_INLINE_ALWAYS_EMPTY;
        }
        return;
    }
    if (re->fast_kind == CH_RE_FAST_TRIM) {
        const uint64_t ws0 = (1ULL << '\t') | (1ULL << '\n') | (1ULL << '\v') |
                             (1ULL << '\f') | (1ULL << '\r') | (1ULL << ' ');
        const uint64_t *m = re->masks[re->fast_class_idx].m;
        if (m[0] == ws0 && m[1] == 0ULL && re->fast_class_min <= 1u) {
            *out_kind = CH_RE_INLINE_TRIM_WS;
            *out_lit_len = (uint8_t)re->fast_class_min;
        }
        return;
    }
    if (re->fast_kind == CH_RE_FAST_LITERAL && !re->fast_eol && !re->fast_wb_start && !re->fast_wb_end) {
        if (re->fast_bol && re->fast_lit_len >= 1u && re->fast_lit_len <= 6u) {
            *out_kind = CH_RE_INLINE_BOL_LIT;
            *out_lit_len = (uint8_t)re->fast_lit_len;
            memcpy(out_lit, re->lit_pool + re->fast_lit_off, re->fast_lit_len);
        } else if (!re->fast_bol && re->fast_lit_len == 1u) {
            *out_kind = CH_RE_INLINE_BYTE_LIT;
            *out_lit_len = 1u;
            out_lit[0] = re->lit_pool[re->fast_lit_off];
        }
    }
}

int32_t ch_re_is_utf8_safe(const ChRegex *re) {
    return (re && re->utf8_safe) ? 1 : 0;
}

int32_t ch_re_is_utf16_safe(const ChRegex *re) {
    return (re && re->utf16_safe) ? 1 : 0;
}

/* ============================================================================
 * Tier-0 Fast Search Helpers
 * ============================================================================ */

static inline int ch_re_memeq_short(const uint8_t *a, const uint8_t *b, size_t n) {
    if (n <= 8u) {
        if (n >= 4u) {
            uint32_t a0, b0, a1, b1;
            memcpy(&a0, a, 4u);
            memcpy(&b0, b, 4u);
            memcpy(&a1, a + n - 4u, 4u);
            memcpy(&b1, b + n - 4u, 4u);
            return ((a0 ^ b0) | (a1 ^ b1)) == 0u;
        }
        if (n >= 2u) {
            uint16_t a0, b0;
            memcpy(&a0, a, 2u);
            memcpy(&b0, b, 2u);
            return a0 == b0 && a[n - 1u] == b[n - 1u];
        }
        return n == 0u || a[0] == b[0];
    }
    if (n <= 16u) {
        uint64_t a0, b0, a1, b1;
        memcpy(&a0, a, 8u);
        memcpy(&b0, b, 8u);
        memcpy(&a1, a + n - 8u, 8u);
        memcpy(&b1, b + n - 8u, 8u);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0ULL;
    }
    size_t i = 0u;
    while (i + 8u <= n) {
        uint64_t av, bv;
        memcpy(&av, a + i, 8u);
        memcpy(&bv, b + i, 8u);
        if (av != bv) return 0;
        i += 8u;
    }
    if (i < n) {
        uint64_t av, bv;
        memcpy(&av, a + n - 8u, 8u);
        memcpy(&bv, b + n - 8u, 8u);
        if (av != bv) return 0;
    }
    return 1;
}

static inline int ch_re_lit_eq(const uint8_t *s, const uint8_t *lit, size_t n) {
    if (n == 0u) return 1;
    if (s[0] != lit[0]) return 0;
    if (n == 1u) return 1;
    if (n == 2u) return s[1] == lit[1];
    if (s[n - 1u] != lit[n - 1u]) return 0;
    if (n == 3u) return s[1] == lit[1];
    if (n == 4u) return s[1] == lit[1] && s[2] == lit[2];
    return ch_re_memeq_short(s + 1u, lit + 1u, n - 2u);
}

static inline int ch_re_memeq_icase(const uint8_t *s, const uint8_t *lower_lit, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (ch_re_ascii_lower(s[i]) != lower_lit[i]) return 0;
    }
    return 1;
}

#if defined(__aarch64__)
static __attribute__((noinline)) const uint8_t *ch_re_verify_lit_vec(
    const uint8_t *hay, size_t base, uint8x16_t eq, const uint8_t *needle, size_t nlen, int icase
) {
    uint64_t lo64 = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 0);
    while (lo64 != 0) {
        unsigned bit = (unsigned)__builtin_ctzll(lo64);
        size_t idx = base + (size_t)(bit >> 3);
        if (nlen <= 2u ||
            (icase ? ch_re_memeq_icase(hay + idx + 1u, needle + 1u, nlen - 2u)
                   : (nlen == 3u ? (hay[idx + 1u] == needle[1])
                                 : ch_re_memeq_short(hay + idx + 1u, needle + 1u, nlen - 2u)))) {
            return hay + idx;
        }
        lo64 &= ~((uint64_t)0xFFu << bit);
    }
    uint64_t hi64 = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 1);
    while (hi64 != 0) {
        unsigned bit = (unsigned)__builtin_ctzll(hi64);
        size_t idx = base + 8u + (size_t)(bit >> 3);
        if (nlen <= 2u ||
            (icase ? ch_re_memeq_icase(hay + idx + 1u, needle + 1u, nlen - 2u)
                   : (nlen == 3u ? (hay[idx + 1u] == needle[1])
                                 : ch_re_memeq_short(hay + idx + 1u, needle + 1u, nlen - 2u)))) {
            return hay + idx;
        }
        hi64 &= ~((uint64_t)0xFFu << bit);
    }
    return NULL;
}
#endif

#if defined(__aarch64__)
static inline void ch_re_count_lit_vec(
    const uint8_t *hay,
    size_t base,
    uint8x16_t eq,
    const uint8_t *needle,
    size_t nlen,
    size_t *min_pos,
    uint64_t *count
) {
    uint64_t lo64 = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 0);
    while (lo64 != 0) {
        unsigned bit = (unsigned)__builtin_ctzll(lo64);
        size_t idx = base + (size_t)(bit >> 3);
        if (idx >= *min_pos &&
            (nlen <= 2u ||
             (nlen == 3u ? (hay[idx + 1u] == needle[1])
                         : ch_re_memeq_short(hay + idx + 1u, needle + 1u, nlen - 2u)))) {
            (*count)++;
            *min_pos = idx + nlen;
        }
        lo64 &= ~((uint64_t)0xFFu << bit);
    }
    uint64_t hi64 = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 1);
    while (hi64 != 0) {
        unsigned bit = (unsigned)__builtin_ctzll(hi64);
        size_t idx = base + 8u + (size_t)(bit >> 3);
        if (idx >= *min_pos &&
            (nlen <= 2u ||
             (nlen == 3u ? (hay[idx + 1u] == needle[1])
                         : ch_re_memeq_short(hay + idx + 1u, needle + 1u, nlen - 2u)))) {
            (*count)++;
            *min_pos = idx + nlen;
        }
        hi64 &= ~((uint64_t)0xFFu << bit);
    }
}
#endif

static inline int ch_re_lit_no_overlap(const uint8_t *needle, size_t nlen) {
    for (size_t k = 1u; k < nlen; k++) {
        if (ch_re_memeq_short(needle, needle + k, nlen - k)) return 0;
    }
    return 1;
}

static inline const uint8_t *ch_re_find_lit(
    const uint8_t *hay, size_t hay_len,
    const uint8_t *needle, size_t nlen,
    int icase
);

/* Count non-overlapping occurrences of `needle[0..nlen)` in `hay[0..hay_len)` in a single pass. */
static uint64_t ch_re_count_lit(
    const uint8_t *hay, size_t hay_len,
    const uint8_t *needle, size_t nlen,
    int icase
) {
    if (nlen == 0u || nlen > hay_len) return 0u;
    if (!icase) {
        const uint8_t b0 = needle[0];
        if (nlen == 1u) {
            uint64_t total = 0u;
            size_t i = 0u;
#if defined(__aarch64__)
            if (hay_len >= 16u) {
                const uint8x16_t v0 = vdupq_n_u8(b0);
                while (i + 64u <= hay_len) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    size_t blk_end = i + 63u * 64u;
                    if (blk_end > hay_len) blk_end = hay_len;
                    while (i + 64u <= blk_end) {
                        uint8x16_t e0 = vceqq_u8(vld1q_u8(hay + i), v0);
                        uint8x16_t e1 = vceqq_u8(vld1q_u8(hay + i + 16u), v0);
                        uint8x16_t e2 = vceqq_u8(vld1q_u8(hay + i + 32u), v0);
                        uint8x16_t e3 = vceqq_u8(vld1q_u8(hay + i + 48u), v0);
                        acc = vsubq_u8(acc, vaddq_u8(vaddq_u8(e0, e1), vaddq_u8(e2, e3)));
                        i += 64u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
                if (i + 16u <= hay_len) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    while (i + 16u <= hay_len) {
                        acc = vsubq_u8(acc, vceqq_u8(vld1q_u8(hay + i), v0));
                        i += 16u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
            }
#endif
            for (; i < hay_len; i++) {
                if (hay[i] == b0) total++;
            }
            return total;
        }
        const size_t end_pos = hay_len - nlen + 1u;
        if (nlen == 2u && needle[0] != needle[1]) {
            /* Distinct 2-byte literal cannot self-overlap: branchless NEON count. */
            const uint8_t b1 = needle[1];
            uint64_t total = 0u;
            size_t i = 0u;
#if defined(__aarch64__)
            if (end_pos >= 16u) {
                const uint8x16_t v0 = vdupq_n_u8(b0);
                const uint8x16_t v1 = vdupq_n_u8(b1);
                while (i + 64u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    size_t blk_end = i + 63u * 64u;
                    if (blk_end > end_pos) blk_end = end_pos;
                    while (i + 64u <= blk_end) {
                        uint8x16_t e0 = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0),
                                                 vceqq_u8(vld1q_u8(hay + i + 1u), v1));
                        uint8x16_t e1 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v0),
                                                 vceqq_u8(vld1q_u8(hay + i + 17u), v1));
                        uint8x16_t e2 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v0),
                                                 vceqq_u8(vld1q_u8(hay + i + 33u), v1));
                        uint8x16_t e3 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v0),
                                                 vceqq_u8(vld1q_u8(hay + i + 49u), v1));
                        acc = vsubq_u8(acc, vaddq_u8(vaddq_u8(e0, e1), vaddq_u8(e2, e3)));
                        i += 64u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
                if (i + 16u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    while (i + 16u <= end_pos) {
                        uint8x16_t eq = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0),
                                                 vceqq_u8(vld1q_u8(hay + i + 1u), v1));
                        acc = vsubq_u8(acc, eq);
                        i += 16u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
            }
#endif
            for (; i < end_pos; i++) {
                if (hay[i] == b0 && hay[i + 1u] == b1) total++;
            }
            return total;
        }
#if defined(__aarch64__)
        if (nlen >= 3u && nlen <= 5u && end_pos >= 16u && ch_re_lit_no_overlap(needle, nlen)) {
            /* Non-overlapping 3..5 byte literal: 100% branchless NEON counting (zero per-hit branches/memcmp). */
            const uint8x16_t v0 = vdupq_n_u8(needle[0]);
            const uint8x16_t v1 = vdupq_n_u8(needle[1]);
            const uint8x16_t v2 = vdupq_n_u8(needle[2]);
            const uint8x16_t v3 = vdupq_n_u8(nlen > 3u ? needle[3] : 0u);
            const uint8x16_t v4 = vdupq_n_u8(nlen > 4u ? needle[4] : 0u);
            uint64_t total = 0u;
            size_t i = 0u;
            if (nlen == 3u) {
                while (i + 64u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    size_t blk_end = i + 63u * 64u;
                    if (blk_end > end_pos) blk_end = end_pos;
                    while (i + 64u <= blk_end) {
                        uint8x16_t e0 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vceqq_u8(vld1q_u8(hay + i + 2u), v2));
                        uint8x16_t e1 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v0), vceqq_u8(vld1q_u8(hay + i + 17u), v1)), vceqq_u8(vld1q_u8(hay + i + 18u), v2));
                        uint8x16_t e2 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v0), vceqq_u8(vld1q_u8(hay + i + 33u), v1)), vceqq_u8(vld1q_u8(hay + i + 34u), v2));
                        uint8x16_t e3 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v0), vceqq_u8(vld1q_u8(hay + i + 49u), v1)), vceqq_u8(vld1q_u8(hay + i + 50u), v2));
                        acc = vsubq_u8(acc, vaddq_u8(vaddq_u8(e0, e1), vaddq_u8(e2, e3)));
                        i += 64u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
                if (i + 16u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    while (i + 16u <= end_pos) {
                        uint8x16_t eq = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vceqq_u8(vld1q_u8(hay + i + 2u), v2));
                        acc = vsubq_u8(acc, eq);
                        i += 16u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
            } else if (nlen == 4u) {
                while (i + 64u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    size_t blk_end = i + 63u * 64u;
                    if (blk_end > end_pos) blk_end = end_pos;
                    while (i + 64u <= blk_end) {
                        uint8x16_t e0 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 2u), v2), vceqq_u8(vld1q_u8(hay + i + 3u), v3)));
                        uint8x16_t e1 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v0), vceqq_u8(vld1q_u8(hay + i + 17u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 18u), v2), vceqq_u8(vld1q_u8(hay + i + 19u), v3)));
                        uint8x16_t e2 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v0), vceqq_u8(vld1q_u8(hay + i + 33u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 34u), v2), vceqq_u8(vld1q_u8(hay + i + 35u), v3)));
                        uint8x16_t e3 = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v0), vceqq_u8(vld1q_u8(hay + i + 49u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 50u), v2), vceqq_u8(vld1q_u8(hay + i + 51u), v3)));
                        acc = vsubq_u8(acc, vaddq_u8(vaddq_u8(e0, e1), vaddq_u8(e2, e3)));
                        i += 64u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
                if (i + 16u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    while (i + 16u <= end_pos) {
                        uint8x16_t eq = vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 2u), v2), vceqq_u8(vld1q_u8(hay + i + 3u), v3)));
                        acc = vsubq_u8(acc, eq);
                        i += 16u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
            } else {
                while (i + 64u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    size_t blk_end = i + 63u * 64u;
                    if (blk_end > end_pos) blk_end = end_pos;
                    while (i + 64u <= blk_end) {
                        uint8x16_t e0 = vandq_u8(vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 2u), v2), vceqq_u8(vld1q_u8(hay + i + 3u), v3))), vceqq_u8(vld1q_u8(hay + i + 4u), v4));
                        uint8x16_t e1 = vandq_u8(vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v0), vceqq_u8(vld1q_u8(hay + i + 17u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 18u), v2), vceqq_u8(vld1q_u8(hay + i + 19u), v3))), vceqq_u8(vld1q_u8(hay + i + 20u), v4));
                        uint8x16_t e2 = vandq_u8(vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v0), vceqq_u8(vld1q_u8(hay + i + 33u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 34u), v2), vceqq_u8(vld1q_u8(hay + i + 35u), v3))), vceqq_u8(vld1q_u8(hay + i + 36u), v4));
                        uint8x16_t e3 = vandq_u8(vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v0), vceqq_u8(vld1q_u8(hay + i + 49u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 50u), v2), vceqq_u8(vld1q_u8(hay + i + 51u), v3))), vceqq_u8(vld1q_u8(hay + i + 52u), v4));
                        acc = vsubq_u8(acc, vaddq_u8(vaddq_u8(e0, e1), vaddq_u8(e2, e3)));
                        i += 64u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
                if (i + 16u <= end_pos) {
                    uint8x16_t acc = vdupq_n_u8(0);
                    while (i + 16u <= end_pos) {
                        uint8x16_t eq = vandq_u8(vandq_u8(vandq_u8(vceqq_u8(vld1q_u8(hay + i), v0), vceqq_u8(vld1q_u8(hay + i + 1u), v1)), vandq_u8(vceqq_u8(vld1q_u8(hay + i + 2u), v2), vceqq_u8(vld1q_u8(hay + i + 3u), v3))), vceqq_u8(vld1q_u8(hay + i + 4u), v4));
                        acc = vsubq_u8(acc, eq);
                        i += 16u;
                    }
                    total += (uint64_t)vaddlvq_u8(acc);
                }
            }
            for (; i < end_pos; i++) {
                if (ch_re_lit_eq(hay + i, needle, nlen)) total++;
            }
            return total;
        }
#endif
        uint64_t total = 0u;
        size_t i = 0u;
        size_t min_pos = 0u;
#if defined(__aarch64__)
        if (end_pos >= 16u) {
            const uint8x16_t v_first = vdupq_n_u8(b0);
            const uint8x16_t v_last = vdupq_n_u8(needle[nlen - 1u]);
            const size_t last_off = nlen - 1u;
            while (i + 64u <= end_pos) {
                uint8x16_t eq0 = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + last_off), v_last));
                uint8x16_t eq1 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 16u + last_off), v_last));
                uint8x16_t eq2 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 32u + last_off), v_last));
                uint8x16_t eq3 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 48u + last_off), v_last));
                uint8x16_t any = vorrq_u8(vorrq_u8(eq0, eq1), vorrq_u8(eq2, eq3));
                if (__builtin_expect(vmaxvq_u8(any) != 0, 0)) {
                    if (vmaxvq_u8(eq0) != 0) ch_re_count_lit_vec(hay, i, eq0, needle, nlen, &min_pos, &total);
                    if (vmaxvq_u8(eq1) != 0) ch_re_count_lit_vec(hay, i + 16u, eq1, needle, nlen, &min_pos, &total);
                    if (vmaxvq_u8(eq2) != 0) ch_re_count_lit_vec(hay, i + 32u, eq2, needle, nlen, &min_pos, &total);
                    if (vmaxvq_u8(eq3) != 0) ch_re_count_lit_vec(hay, i + 48u, eq3, needle, nlen, &min_pos, &total);
                }
                i += 64u;
            }
            while (i + 16u <= end_pos) {
                uint8x16_t eq = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v_first),
                                         vceqq_u8(vld1q_u8(hay + i + last_off), v_last));
                if (__builtin_expect(vmaxvq_u8(eq) != 0, 0)) {
                    ch_re_count_lit_vec(hay, i, eq, needle, nlen, &min_pos, &total);
                }
                i += 16u;
            }
        }
#endif
        size_t pos = i < min_pos ? min_pos : i;
        const uint8_t *end = hay + end_pos;
        const uint8_t *p = hay + pos;
        while (p < end) {
            const uint8_t *hit = (const uint8_t *)memchr(p, b0, (size_t)(end - p));
            if (!hit) break;
            if (ch_re_lit_eq(hit + 1u, needle + 1u, nlen - 1u)) {
                total++;
                p = hit + nlen;
            } else {
                p = hit + 1u;
            }
        }
        return total;
    }
    uint64_t total = 0u;
    size_t pos = 0u;
    while (pos + nlen <= hay_len) {
        const uint8_t *hit = ch_re_find_lit(hay + pos, hay_len - pos, needle, nlen, 1);
        if (!hit) break;
        total++;
        pos = (size_t)(hit - hay) + nlen;
    }
    return total;
}

static inline const uint8_t *ch_re_find_lit(
    const uint8_t *hay, size_t hay_len,
    const uint8_t *needle, size_t nlen,
    int icase
) {
    if (nlen == 0) return hay;
    if (nlen > hay_len) return NULL;
    size_t limit = hay_len - nlen;
    if (!icase) {
        uint8_t b0 = needle[0];
        if (nlen == 1) return (const uint8_t *)memchr(hay, b0, hay_len);
        size_t i = 0;
#if defined(__aarch64__)
        if (limit + 1u >= 16u) {
            uint8_t bL = needle[nlen - 1u];
            uint8x16_t v_first = vdupq_n_u8(b0);
            uint8x16_t v_last = vdupq_n_u8(bL);
            size_t last_off = nlen - 1u;
            size_t end_pos = limit + 1u;
            while (i + 64u <= end_pos) {
                uint8x16_t eq0 = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + last_off), v_last));
                uint8x16_t eq1 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 16u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 16u + last_off), v_last));
                uint8x16_t eq2 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 32u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 32u + last_off), v_last));
                uint8x16_t eq3 = vandq_u8(vceqq_u8(vld1q_u8(hay + i + 48u), v_first),
                                          vceqq_u8(vld1q_u8(hay + i + 48u + last_off), v_last));
                uint8x16_t any = vorrq_u8(vorrq_u8(eq0, eq1), vorrq_u8(eq2, eq3));
                if (__builtin_expect(vmaxvq_u8(any) != 0, 0)) {
                    const uint8_t *hit;
                    if (vmaxvq_u8(eq0) != 0 && (hit = ch_re_verify_lit_vec(hay, i, eq0, needle, nlen, 0)) != NULL) return hit;
                    if (vmaxvq_u8(eq1) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 16u, eq1, needle, nlen, 0)) != NULL) return hit;
                    if (vmaxvq_u8(eq2) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 32u, eq2, needle, nlen, 0)) != NULL) return hit;
                    if (vmaxvq_u8(eq3) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 48u, eq3, needle, nlen, 0)) != NULL) return hit;
                }
                i += 64u;
            }
            while (i + 16u <= end_pos) {
                uint8x16_t eq = vandq_u8(vceqq_u8(vld1q_u8(hay + i), v_first),
                                         vceqq_u8(vld1q_u8(hay + i + last_off), v_last));
                if (__builtin_expect(vmaxvq_u8(eq) != 0, 0)) {
                    const uint8_t *hit = ch_re_verify_lit_vec(hay, i, eq, needle, nlen, 0);
                    if (hit != NULL) return hit;
                }
                i += 16u;
            }
        }
#endif
        const uint8_t *p = hay + i;
        const uint8_t *end = hay + limit + 1u;
        while (p < end) {
            const uint8_t *hit = (const uint8_t *)memchr(p, b0, (size_t)(end - p));
            if (!hit) return NULL;
            if (ch_re_lit_eq(hit + 1u, needle + 1u, nlen - 1u)) return hit;
            p = hit + 1u;
        }
        return NULL;
    } else {
        uint8_t lo = needle[0];
        uint8_t hi = (lo >= 'a' && lo <= 'z') ? (uint8_t)(lo - 32) : lo;
        size_t i = 0;
#if defined(__aarch64__)
        if (nlen >= 2u && limit + 1u >= 16u) {
            uint8_t loL = needle[nlen - 1u];
            uint8x16_t v_m0 = vdupq_n_u8((lo >= 'a' && lo <= 'z') ? 0x20u : 0x00u);
            uint8x16_t v_mL = vdupq_n_u8((loL >= 'a' && loL <= 'z') ? 0x20u : 0x00u);
            uint8x16_t v_first = vdupq_n_u8(lo);
            uint8x16_t v_last = vdupq_n_u8(loL);
            size_t last_off = nlen - 1u;
            size_t end_pos = limit + 1u;
            while (i + 64u <= end_pos) {
                uint8x16_t eq0 = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(hay + i), v_m0), v_first),
                                          vceqq_u8(vorrq_u8(vld1q_u8(hay + i + last_off), v_mL), v_last));
                uint8x16_t eq1 = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 16u), v_m0), v_first),
                                          vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 16u + last_off), v_mL), v_last));
                uint8x16_t eq2 = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 32u), v_m0), v_first),
                                          vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 32u + last_off), v_mL), v_last));
                uint8x16_t eq3 = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 48u), v_m0), v_first),
                                          vceqq_u8(vorrq_u8(vld1q_u8(hay + i + 48u + last_off), v_mL), v_last));
                uint8x16_t any = vorrq_u8(vorrq_u8(eq0, eq1), vorrq_u8(eq2, eq3));
                if (__builtin_expect(vmaxvq_u8(any) != 0, 0)) {
                    const uint8_t *hit;
                    if (vmaxvq_u8(eq0) != 0 && (hit = ch_re_verify_lit_vec(hay, i, eq0, needle, nlen, 1)) != NULL) return hit;
                    if (vmaxvq_u8(eq1) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 16u, eq1, needle, nlen, 1)) != NULL) return hit;
                    if (vmaxvq_u8(eq2) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 32u, eq2, needle, nlen, 1)) != NULL) return hit;
                    if (vmaxvq_u8(eq3) != 0 && (hit = ch_re_verify_lit_vec(hay, i + 48u, eq3, needle, nlen, 1)) != NULL) return hit;
                }
                i += 64u;
            }
            while (i + 16u <= end_pos) {
                uint8x16_t eq = vandq_u8(vceqq_u8(vorrq_u8(vld1q_u8(hay + i), v_m0), v_first),
                                         vceqq_u8(vorrq_u8(vld1q_u8(hay + i + last_off), v_mL), v_last));
                if (__builtin_expect(vmaxvq_u8(eq) != 0, 0)) {
                    const uint8_t *hit = ch_re_verify_lit_vec(hay, i, eq, needle, nlen, 1);
                    if (hit != NULL) return hit;
                }
                i += 16u;
            }
        } else if (lo != hi && limit + 1u >= 16u) {
            uint8x16_t v_mask20 = vdupq_n_u8(0x20u);
            uint8x16_t v_lo = vdupq_n_u8(lo);
            size_t end_pos = limit + 1u;
            while (i + 16u <= end_pos) {
                uint8x16_t chunk = vld1q_u8(hay + i);
                uint8x16_t eq = vceqq_u8(vorrq_u8(chunk, v_mask20), v_lo);
                if (__builtin_expect(vmaxvq_u8(eq) != 0, 0)) {
                    const uint8_t *hit = ch_re_verify_lit_vec(hay, i, eq, needle, 1u, 1);
                    if (hit != NULL) return hit;
                }
                i += 16u;
            }
        }
#endif
        if (lo == hi) {
            if (nlen == 1u) return (const uint8_t *)memchr(hay + i, lo, hay_len - i);
            const uint8_t *p = hay + i;
            const uint8_t *end = hay + limit + 1u;
            while (p < end) {
                const uint8_t *hit = (const uint8_t *)memchr(p, lo, (size_t)(end - p));
                if (!hit) return NULL;
                if (ch_re_memeq_icase(hit + 1u, needle + 1u, nlen - 1u)) return hit;
                p = hit + 1u;
            }
            return NULL;
        }
        for (; i <= limit; i++) {
            uint8_t c = hay[i];
            if ((c == lo || c == hi) && (nlen == 1u || ch_re_memeq_icase(hay + i + 1u, needle + 1u, nlen - 1u))) {
                return hay + i;
            }
        }
        return NULL;
    }
}

static inline int32_t ch_re_exec_fast_tier0(
    const ChRegex *re,
    const uint8_t *s,
    size_t len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_start,
    int32_t *out_end
) {
    switch (re->fast_kind) {
    case CH_RE_FAST_NEVER:
        return 0;
    case CH_RE_FAST_LITERAL:
    case CH_RE_FAST_LITERAL_ICASE: {
        int ic = (re->fast_kind == CH_RE_FAST_LITERAL_ICASE);
        const uint8_t *lit = re->lit_pool + re->fast_lit_off;
        size_t llen = re->fast_lit_len;
        if (re->fast_bol) {
            if (start_pos > 0 || llen > len) return 0;
            if (re->fast_eol && llen != len) return 0;
            if (ic ? !ch_re_memeq_icase(s, lit, llen) : !ch_re_lit_eq(s, lit, llen)) return 0;
            if (re->fast_wb_start && !ch_re_is_word(s[0])) return 0;
            if (re->fast_wb_end) {
                int lw = ch_re_is_word(s[llen - 1]);
                int rw = (llen < len) && ch_re_is_word(s[llen]);
                if (lw == rw) return 0;
            }
            *out_start = 0;
            *out_end = (int32_t)llen;
            return 1;
        }
        if (sticky) {
            if (start_pos + llen > len) return 0;
            if (re->fast_eol && start_pos + llen != len) return 0;
            if (ic ? !ch_re_memeq_icase(s + start_pos, lit, llen) : !ch_re_lit_eq(s + start_pos, lit, llen)) return 0;
            if (re->fast_wb_start) {
                int lw = (start_pos > 0) && ch_re_is_word(s[start_pos - 1]);
                int rw = ch_re_is_word(s[start_pos]);
                if (lw == rw) return 0;
            }
            if (re->fast_wb_end) {
                size_t e = start_pos + llen;
                int lw = ch_re_is_word(s[e - 1]);
                int rw = (e < len) && ch_re_is_word(s[e]);
                if (lw == rw) return 0;
            }
            *out_start = (int32_t)start_pos;
            *out_end = (int32_t)(start_pos + llen);
            return 1;
        }
        if (re->fast_eol) {
            if (llen > len || start_pos > len - llen) return 0;
            size_t p = len - llen;
            if (ic ? !ch_re_memeq_icase(s + p, lit, llen) : !ch_re_lit_eq(s + p, lit, llen)) return 0;
            if (re->fast_wb_start) {
                int lw = (p > 0) && ch_re_is_word(s[p - 1]);
                int rw = ch_re_is_word(s[p]);
                if (lw == rw) return 0;
            }
            if (re->fast_wb_end && !ch_re_is_word(s[len - 1])) return 0;
            *out_start = (int32_t)p;
            *out_end = (int32_t)len;
            return 1;
        }
        size_t pos = start_pos;
        while (pos + llen <= len) {
            const uint8_t *hit = ch_re_find_lit(s + pos, len - pos, lit, llen, ic);
            if (!hit) return 0;
            size_t p = (size_t)(hit - s);
            int ok = 1;
            if (re->fast_wb_start) {
                int lw = (p > 0) && ch_re_is_word(s[p - 1]);
                int rw = ch_re_is_word(s[p]);
                if (lw == rw) ok = 0;
            }
            if (ok && re->fast_wb_end) {
                size_t e = p + llen;
                int lw = ch_re_is_word(s[e - 1]);
                int rw = (e < len) && ch_re_is_word(s[e]);
                if (lw == rw) ok = 0;
            }
            if (ok) {
                *out_start = (int32_t)p;
                *out_end = (int32_t)(p + llen);
                return 1;
            }
            pos = p + 1;
        }
        return 0;
    }
    case CH_RE_FAST_CLASS_PLUS: {
        const uint64_t *m = re->masks[re->fast_class_idx].m;
        uint32_t minr = re->fast_class_min;
        uint32_t maxr = re->fast_class_max;
        if (sticky) {
            if (re->fast_wb_start && start_pos > 0u && ch_re_is_word(s[start_pos - 1u])) return 0;
            size_t lim = (maxr == CH_RE_INF || (size_t)maxr > len - start_pos) ? len : (start_pos + (size_t)maxr);
            size_t p = ch_re_skip_mask(m, s, lim, start_pos);
            if ((uint32_t)(p - start_pos) >= minr) {
                *out_start = (int32_t)start_pos;
                *out_end = (int32_t)p;
                return 1;
            }
            return 0;
        }
        size_t pos = start_pos;
        if (re->fast_wb_start && pos > 0u && ch_re_is_word(s[pos - 1u])) {
            pos = ch_re_skip_mask(m, s, len, pos);
        }
        while (pos < len) {
            pos = ch_re_find_mask(m, s, len, pos);
            if (pos >= len) return 0;
            size_t lim = (maxr == CH_RE_INF || (size_t)maxr > len - pos) ? len : (pos + (size_t)maxr);
            size_t p = ch_re_skip_mask(m, s, lim, pos + 1u);
            if ((uint32_t)(p - pos) >= minr) {
                *out_start = (int32_t)pos;
                *out_end = (int32_t)p;
                return 1;
            }
            pos = p;
        }
        return 0;
    }
    case CH_RE_FAST_LAZY_PAIR: {
        uint8_t d = re->fast_pair_delim;
        if (start_pos >= len) return 0;
        size_t open_pos;
        if (sticky) {
            if (s[start_pos] != d) return 0;
            open_pos = start_pos;
        } else {
            const uint8_t *open = (const uint8_t *)memchr(s + start_pos, d, len - start_pos);
            if (!open) return 0;
            open_pos = (size_t)(open - s);
        }
        if (open_pos + 1u >= len) return 0;
        const uint8_t *close = (const uint8_t *)memchr(s + open_pos + 1u, d, len - open_pos - 1u);
        if (!close) return 0;
        *out_start = (int32_t)open_pos;
        *out_end = (int32_t)((size_t)(close - s) + 1u);
        return 1;
    }
    case CH_RE_FAST_TRIM: {
        const uint64_t *m = re->masks[re->fast_class_idx].m;
        uint32_t minr = re->fast_class_min;
        if (start_pos == 0u) {
            size_t lead = ch_re_skip_mask(m, s, len, 0u);
            if (lead >= (size_t)minr) {
                *out_start = 0;
                *out_end = (int32_t)lead;
                return 1;
            }
        }
        if (sticky) {
            size_t end = ch_re_skip_mask(m, s, len, start_pos);
            if (end == len && (end - start_pos) >= (size_t)minr) {
                *out_start = (int32_t)start_pos;
                *out_end = (int32_t)len;
                return 1;
            }
            return 0;
        }
        size_t tail = len;
        while (tail > start_pos && mask_test(m, s[tail - 1u])) tail--;
        if (len - tail >= (size_t)minr) {
            *out_start = (int32_t)tail;
            *out_end = (int32_t)len;
            return 1;
        }
        return 0;
    }
    default:
        return -2;
    }
}

/* ============================================================================
 * Tier-2 Backtracking Bytecode VM (Exact ECMA-262 Semantics)
 * ============================================================================ */

typedef enum {
    BT_SPLIT = 0,
    BT_REP_GREEDY,   /* backtrack from pos down to min_pos */
    BT_REP_LAZY_CLASS,
    BT_REP_LAZY_CHAR,
    BT_REP_LAZY_DOT,
    BT_LOOP_LAZY,    /* enter loop body lazily at pos */
} BtKind;

typedef struct {
    uint8_t kind;
    uint8_t aux8;    /* icase / dotall / loop_id */
    uint16_t aux16;  /* mask_idx / char byte */
    uint32_t pc;
    uint32_t pos;
    uint32_t limit;  /* min_pos for greedy, max_pos for lazy */
    uint32_t undo_mark;
} ChReBt;

typedef enum {
    UNDO_CAP = 0,
    UNDO_LOOP_CNT,
    UNDO_LOOP_POS,
} UndoKind;

typedef struct {
    uint8_t kind;
    uint8_t pad_;
    uint16_t idx;
    int32_t old_val;
} ChReUndo;

#define STACK_BT_INIT 64
#define STACK_UNDO_INIT 64

typedef struct {
    ChReBt stack_bt[STACK_BT_INIT];
    ChReBt *bt;
    uint32_t bt_len;
    uint32_t bt_cap;

    ChReUndo stack_undo[STACK_UNDO_INIT];
    ChReUndo *undo;
    uint32_t undo_len;
    uint32_t undo_cap;

    int32_t stack_caps[CH_RE_MAX_CAPTURES * 2];
    int32_t *caps;
    int32_t loop_cnt[CH_RE_MAX_LOOPS];
    int32_t loop_pos[CH_RE_MAX_LOOPS];
    int32_t steps_left;
    int look_depth;
} ChReVm;

static inline void vm_reset_caps(int32_t *caps, int32_t num_caps) {
    const int32_t n = num_caps * 2;
    const uint64_t neg1 = UINT64_MAX;
    if (__builtin_expect(n <= 8, 1)) {
        memcpy(caps, &neg1, 8);
        if (n > 2) memcpy(caps + 2, &neg1, 8);
        if (n > 4) memcpy(caps + 4, &neg1, 8);
        if (n > 6) memcpy(caps + 6, &neg1, 8);
        return;
    }
    int32_t i = 0;
    for (; i + 2 <= n; i += 2) {
        __asm__("" : "+r"(caps));
        memcpy(caps + i, &neg1, 8);
    }
    if (i < n) caps[i] = -1;
}

static inline int vm_init(ChReVm *vm, int32_t num_caps, int32_t max_steps) {
    vm->bt = vm->stack_bt;
    vm->bt_len = 0;
    vm->bt_cap = STACK_BT_INIT;
    vm->undo = vm->stack_undo;
    vm->undo_len = 0;
    vm->undo_cap = STACK_UNDO_INIT;
    if (num_caps <= CH_RE_MAX_CAPTURES) {
        vm->caps = vm->stack_caps;
    } else {
        vm->caps = (int32_t *)malloc((size_t)num_caps * 2u * sizeof(int32_t));
        if (!vm->caps) return 0;
    }
    vm_reset_caps(vm->caps, num_caps);
    vm->steps_left = max_steps > 0 ? max_steps : CH_RE_DEFAULT_MAX_STEPS;
    vm->look_depth = 0;
    return 1;
}

static inline void vm_destroy(ChReVm *vm) {
    if (vm->bt != vm->stack_bt) free(vm->bt);
    if (vm->undo != vm->stack_undo) free(vm->undo);
    if (vm->caps && vm->caps != vm->stack_caps) free(vm->caps);
}

static int vm_push_bt(ChReVm *vm, ChReBt e) {
    if (vm->bt_len >= vm->bt_cap) {
        if (vm->bt_cap >= CH_RE_MAX_BACKTRACK) return 0;
        uint32_t ncap = vm->bt_cap * 2u;
        ChReBt *nb;
        if (vm->bt == vm->stack_bt) {
            nb = (ChReBt *)malloc((size_t)ncap * sizeof(ChReBt));
            if (!nb) return 0;
            memcpy(nb, vm->stack_bt, (size_t)vm->bt_len * sizeof(ChReBt));
        } else {
            nb = (ChReBt *)realloc(vm->bt, (size_t)ncap * sizeof(ChReBt));
            if (!nb) return 0;
        }
        vm->bt = nb;
        vm->bt_cap = ncap;
    }
    vm->bt[vm->bt_len++] = e;
    return 1;
}

static inline int vm_push_undo(ChReVm *vm, uint8_t kind, uint16_t idx, int32_t old_val) {
    if (vm->bt_len == 0 && vm->look_depth == 0) return 1; /* nothing can backtrack past here */
    if (vm->undo_len >= vm->undo_cap) {
        if (vm->undo_cap >= CH_RE_MAX_BACKTRACK * 2u) return 0;
        uint32_t ncap = vm->undo_cap * 2u;
        ChReUndo *nu;
        if (vm->undo == vm->stack_undo) {
            nu = (ChReUndo *)malloc((size_t)ncap * sizeof(ChReUndo));
            if (!nu) return 0;
            memcpy(nu, vm->stack_undo, (size_t)vm->undo_len * sizeof(ChReUndo));
        } else {
            nu = (ChReUndo *)realloc(vm->undo, (size_t)ncap * sizeof(ChReUndo));
            if (!nu) return 0;
        }
        vm->undo = nu;
        vm->undo_cap = ncap;
    }
    vm->undo[vm->undo_len].kind = kind;
    vm->undo[vm->undo_len].pad_ = 0;
    vm->undo[vm->undo_len].idx = idx;
    vm->undo[vm->undo_len].old_val = old_val;
    vm->undo_len++;
    return 1;
}

static inline void vm_rollback_undo(ChReVm *vm, uint32_t mark) {
    while (vm->undo_len > mark) {
        ChReUndo u = vm->undo[--vm->undo_len];
        if (u.kind == UNDO_CAP) vm->caps[u.idx] = u.old_val;
        else if (u.kind == UNDO_LOOP_CNT) vm->loop_cnt[u.idx] = u.old_val;
        else vm->loop_pos[u.idx] = u.old_val;
    }
}

/* Execute bytecode starting at `entry_pc` and `start_pos` in direction `dir` (+1 forward, -1 backward).
 * Returns 1 = matched, 0 = no match, -1 = bailout. */
static int32_t vm_run(
    const ChRegex *re,
    ChReVm *vm,
    const uint8_t *s,
    size_t len,
    uint32_t entry_pc,
    uint32_t start_pos,
    uint32_t bt_floor,
    int dir
) {
    const ChReInsn *code = re->code;
    uint32_t pc = entry_pc;
    uint32_t pos = start_pos;
    uint32_t ulen = (uint32_t)len;

    for (;;) {
        ChReInsn ins = code[pc++];
        switch ((ChReOp)ins.op) {
        case OP_MATCH:
        case OP_LOOK_MATCH:
            return 1;

        case OP_FAIL:
            goto backtrack;

        case OP_CHAR:
            if (dir > 0) {
                if (pos >= ulen || (uint32_t)s[pos] != ins.a) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || (uint32_t)s[pos - 1u] != ins.a) goto backtrack;
                pos--;
            }
            break;

        case OP_CHAR_ICASE:
            if (dir > 0) {
                if (pos >= ulen || ch_re_ascii_lower(s[pos]) != (uint8_t)ins.a) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || ch_re_ascii_lower(s[pos - 1u]) != (uint8_t)ins.a) goto backtrack;
                pos--;
            }
            break;

        case OP_LIT:
            if (pos + ins.b > ulen || memcmp(s + pos, re->lit_pool + ins.a, ins.b) != 0) goto backtrack;
            pos += ins.b;
            break;

        case OP_LIT_ICASE:
            if (pos + ins.b > ulen || !ch_re_memeq_icase(s + pos, re->lit_pool + ins.a, ins.b)) goto backtrack;
            pos += ins.b;
            break;

        case OP_DOT:
            if (dir > 0) {
                if (pos >= ulen || ch_re_is_line_term(s[pos])) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || ch_re_is_line_term(s[pos - 1u])) goto backtrack;
                pos--;
            }
            break;

        case OP_ANY:
            if (dir > 0) {
                if (pos >= ulen) goto backtrack;
                pos++;
            } else {
                if (pos == 0) goto backtrack;
                pos--;
            }
            break;

        case OP_CLASS:
            if (dir > 0) {
                if (pos >= ulen || !mask_test(re->masks[ins.a].m, s[pos])) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || !mask_test(re->masks[ins.a].m, s[pos - 1u])) goto backtrack;
                pos--;
            }
            break;

        case OP_BOL:
            if (pos != 0 && !(ins.a && ch_re_is_line_term(s[pos - 1]))) goto backtrack;
            break;

        case OP_EOL:
            if (pos != ulen && !(ins.a && ch_re_is_line_term(s[pos]))) goto backtrack;
            break;

        case OP_WB: {
            int lw = (pos > 0) && ch_re_is_word(s[pos - 1]);
            int rw = (pos < ulen) && ch_re_is_word(s[pos]);
            if (lw == rw) goto backtrack;
            break;
        }

        case OP_NWB: {
            int lw = (pos > 0) && ch_re_is_word(s[pos - 1]);
            int rw = (pos < ulen) && ch_re_is_word(s[pos]);
            if (lw != rw) goto backtrack;
            break;
        }

        case OP_JUMP:
            pc = ins.a;
            break;

        case OP_SPLIT: {
            if (--vm->steps_left <= 0) return -1;
            if (dir > 0) {
                /* Fail-fast lookahead: if arm A begins with a single-position check (optionally
                 * preceded by up to 2 OP_SAVE capture markers) that cannot match at `pos`,
                 * jump straight to arm B without pushing/popping a backtrack frame. */
                uint32_t apc = ins.a;
                if (apc < re->code_len && code[apc].op == OP_SAVE) apc++;
                if (apc < re->code_len && code[apc].op == OP_SAVE) apc++;
                if (apc < re->code_len) {
                    const ChReInsn first = code[apc];
                    int failFirst = 0;
                    switch ((ChReOp)first.op) {
                    case OP_CHAR:
                        failFirst = (pos >= ulen || (uint32_t)s[pos] != first.a);
                        break;
                    case OP_CHAR_ICASE:
                        failFirst = (pos >= ulen || ch_re_ascii_lower(s[pos]) != (uint8_t)first.a);
                        break;
                    case OP_LIT:
                        failFirst = (pos + first.b > ulen || (first.b > 0 && s[pos] != re->lit_pool[first.a]));
                        break;
                    case OP_LIT_ICASE:
                        failFirst = (pos + first.b > ulen || (first.b > 0 && ch_re_ascii_lower(s[pos]) != ch_re_ascii_lower(re->lit_pool[first.a])));
                        break;
                    case OP_CLASS:
                        failFirst = (pos >= ulen || !mask_test(re->masks[first.a].m, s[pos]));
                        break;
                    case OP_DOT:
                        failFirst = (pos >= ulen || ch_re_is_line_term(s[pos]));
                        break;
                    case OP_ANY:
                        failFirst = (pos >= ulen);
                        break;
                    case OP_BOL:
                        failFirst = (pos != 0 && !(first.a && ch_re_is_line_term(s[pos - 1])));
                        break;
                    case OP_EOL:
                        failFirst = (pos != ulen && !(first.a && ch_re_is_line_term(s[pos])));
                        break;
                    default:
                        break;
                    }
                    if (failFirst) {
                        pc = ins.b;
                        break;
                    }
                }
            }
            ChReBt e;
            e.kind = BT_SPLIT;
            e.aux8 = 0;
            e.aux16 = 0;
            e.pc = ins.b;
            e.pos = pos;
            e.limit = 0;
            e.undo_mark = vm->undo_len;
            if (!vm_push_bt(vm, e)) return -1;
            pc = ins.a;
            break;
        }

        case OP_SAVE: {
            uint16_t slot = (uint16_t)ins.a;
            int32_t oldv = vm->caps[slot];
            if (oldv != (int32_t)pos) {
                if (!vm_push_undo(vm, UNDO_CAP, slot, oldv)) return -1;
                vm->caps[slot] = (int32_t)pos;
            }
            break;
        }

        case OP_CLEAR_CAPS: {
            for (uint32_t g = ins.a; g <= ins.b; g++) {
                uint16_t s0 = (uint16_t)(g * 2u);
                uint16_t s1 = (uint16_t)(g * 2u + 1u);
                if (vm->caps[s0] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s0, vm->caps[s0])) return -1;
                    vm->caps[s0] = -1;
                }
                if (vm->caps[s1] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s1, vm->caps[s1])) return -1;
                    vm->caps[s1] = -1;
                }
            }
            break;
        }

        case OP_BACKREF: {
            int32_t cs = -1, ce = -1;
            if (ins.c == 0) {
                uint32_t g = ins.a;
                if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                    cs = vm->caps[g * 2u];
                    ce = vm->caps[g * 2u + 1u];
                }
            } else {
                uint32_t mask = ins.a;
                while (mask) {
                    uint32_t g = (uint32_t)__builtin_ctz(mask);
                    mask &= mask - 1u;
                    if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                        cs = vm->caps[g * 2u];
                        ce = vm->caps[g * 2u + 1u];
                        break;
                    }
                }
            }
            if (cs < 0 || ce < 0) break; /* ECMA-262: unset capture matches empty */
            uint32_t clen = (uint32_t)(ce - cs);
            uint32_t cmp_pos;
            if (dir > 0) {
                if (pos + clen > ulen) goto backtrack;
                cmp_pos = pos;
            } else {
                if (pos < clen) goto backtrack;
                cmp_pos = pos - clen;
            }
            if (ins.b) {
                for (uint32_t i = 0; i < clen; i++) {
                    if (ch_re_ascii_lower(s[cmp_pos + i]) != ch_re_ascii_lower(s[(uint32_t)cs + i])) goto backtrack;
                }
            } else {
                if (clen > 0 && memcmp(s + cmp_pos, s + cs, clen) != 0) goto backtrack;
            }
            pos = (dir > 0) ? (pos + clen) : (pos - clen);
            break;
        }

        case OP_LOOKAHEAD:
        case OP_LOOKBEHIND: {
            if (vm->look_depth >= CH_RE_MAX_LOOKAHEAD_DEPTH) return -1;
            uint32_t save_bt = vm->bt_len;
            uint32_t save_undo = vm->undo_len;
            int sub_dir = (ins.op == OP_LOOKBEHIND) ? -1 : 1;
            vm->look_depth++;
            int32_t r = vm_run(re, vm, s, len, ins.a, pos, save_bt, sub_dir);
            vm->look_depth--;
            vm->bt_len = save_bt; /* discard lookaround's internal choice points */
            if (r < 0) return -1;
            if (ins.b) {
                /* Positive lookaround: keep captures (undo entries stay on trail for outer backtrack!) */
                if (!r) {
                    vm_rollback_undo(vm, save_undo);
                    goto backtrack;
                }
            } else {
                /* Negative lookaround: always discard inner capture writes */
                vm_rollback_undo(vm, save_undo);
                if (r) goto backtrack;
            }
            break;
        }

        case OP_REP_CLASS_GREEDY: {
            const uint64_t *m = re->masks[ins.a].m;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - pos) ? ulen : (pos + maxr);
            pos = (uint32_t)ch_re_skip_mask(m, s, (size_t)lim, (size_t)pos);
            if (pos - start < minr) goto backtrack;
            if (pos > start + minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = start + minr;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CLASS_LAZY: {
            const uint64_t *m = re->masks[ins.a].m;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            if (minr > ulen - pos) goto backtrack;
            for (uint32_t k = 0; k < minr; k++) {
                if (!mask_test(m, s[pos])) goto backtrack;
                pos++;
            }
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - start) ? ulen : (start + maxr);
            if (pos < lim) {
                ChReBt e;
                e.kind = BT_REP_LAZY_CLASS;
                e.aux8 = 0;
                e.aux16 = (uint16_t)ins.a;
                e.pc = pc;
                e.pos = pos;
                e.limit = lim;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CHAR_GREEDY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            int ic = (ins.a >> 8u) != 0;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - pos) ? ulen : (pos + maxr);
            if (ic) {
                while (pos < lim && ch_re_ascii_lower(s[pos]) == ch) pos++;
            } else {
                while (pos < lim && s[pos] == ch) pos++;
            }
            if (pos - start < minr) goto backtrack;
            if (pos > start + minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = start + minr;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CHAR_LAZY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            int ic = (ins.a >> 8u) != 0;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            if (minr > ulen - pos) goto backtrack;
            for (uint32_t k = 0; k < minr; k++) {
                uint8_t sc = ic ? ch_re_ascii_lower(s[pos]) : s[pos];
                if (sc != ch) goto backtrack;
                pos++;
            }
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - start) ? ulen : (start + maxr);
            if (pos < lim) {
                ChReBt e;
                e.kind = BT_REP_LAZY_CHAR;
                e.aux8 = (uint8_t)ic;
                e.aux16 = ch;
                e.pc = pc;
                e.pos = pos;
                e.limit = lim;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_DOT_GREEDY: {
            int dotall = (ins.a != 0);
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - pos) ? ulen : (pos + maxr);
            if (dotall) {
                pos = lim;
            } else {
                while (pos < lim && !ch_re_is_line_term(s[pos])) pos++;
            }
            if (pos - start < minr) goto backtrack;
            if (pos > start + minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = start + minr;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_DOT_LAZY: {
            int dotall = (ins.a != 0);
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            if (minr > ulen - pos) goto backtrack;
            if (dotall) {
                pos += minr;
            } else {
                for (uint32_t k = 0; k < minr; k++) {
                    if (ch_re_is_line_term(s[pos])) goto backtrack;
                    pos++;
                }
            }
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - start) ? ulen : (start + maxr);
            if (pos < lim) {
                ChReBt e;
                e.kind = BT_REP_LAZY_DOT;
                e.aux8 = (uint8_t)dotall;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos;
                e.limit = lim;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_LOOP_INIT: {
            uint8_t lid = (uint8_t)ins.a;
            if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
            if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
            vm->loop_cnt[lid] = 0;
            vm->loop_pos[lid] = -1;
            break;
        }

        case OP_LOOP_STEP: {
            uint8_t lid = (uint8_t)(ins.a & 0xFFu);
            uint8_t greedy = (uint8_t)((ins.a >> 8u) & 1u);
            uint32_t exit_pc = ins.a >> 16u;
            uint32_t minr = ins.b;
            uint32_t maxr = ins.c;
            uint32_t cnt = (uint32_t)vm->loop_cnt[lid];
            if (cnt < minr) {
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = -1; /* mandatory iteration allows empty match */
                break; /* fall through to body */
            }
            if (cnt >= maxr) {
                pc = exit_pc;
                break;
            }
            if (greedy) {
                /* Push exit as fallback, then execute body with empty-match guard */
                ChReBt e;
                e.kind = BT_SPLIT;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = exit_pc;
                e.pos = pos;
                e.limit = 0;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = (int32_t)pos;
                break; /* fall through to body */
            } else {
                /* Lazy: push body entry as fallback, jump to exit */
                ChReBt e;
                e.kind = BT_LOOP_LAZY;
                e.aux8 = lid;
                e.aux16 = 0;
                e.pc = pc; /* body_pc */
                e.pos = pos;
                e.limit = cnt + 1u;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                pc = exit_pc;
                break;
            }
        }

        case OP_LOOP_CHECK: {
            if (--vm->steps_left <= 0) return -1;
            uint8_t lid = (uint8_t)ins.a;
            if (vm->loop_pos[lid] >= 0 && (int32_t)pos == vm->loop_pos[lid]) {
                goto backtrack;
            }
            pc = ins.b;
            break;
        }
        }
        continue;

    backtrack:
        if (--vm->steps_left <= 0) return -1;
        if (vm->bt_len <= bt_floor) return 0;
        ChReBt *top = &vm->bt[vm->bt_len - 1u];
        vm_rollback_undo(vm, top->undo_mark);
        switch ((BtKind)top->kind) {
        case BT_SPLIT:
            pc = top->pc;
            pos = top->pos;
            vm->bt_len--;
            break;
        case BT_REP_GREEDY: {
            pc = top->pc;
            uint32_t cand = top->pos;
            const uint32_t lim = top->limit;
            if (dir > 0) {
                uint32_t npc = pc;
                if (npc < re->code_len && code[npc].op == OP_SAVE) npc++;
                if (npc < re->code_len && code[npc].op == OP_SAVE) npc++;
                if (npc < re->code_len) {
                    const ChReInsn follow = code[npc];
                    if (follow.op == OP_EOL && follow.a == 0) {
                        if (cand < ulen) {
                            vm->bt_len--;
                            goto backtrack;
                        }
                    } else if (follow.op == OP_CHAR) {
                        const uint8_t target = (uint8_t)follow.a;
                        int found = 0;
                        for (;;) {
                            if (cand < ulen && s[cand] == target) { found = 1; break; }
                            if (cand == lim) break;
                            cand--;
                        }
                        if (!found) { vm->bt_len--; goto backtrack; }
                    } else if (follow.op == OP_CHAR_ICASE) {
                        const uint8_t target = (uint8_t)follow.a;
                        int found = 0;
                        for (;;) {
                            if (cand < ulen && ch_re_ascii_lower(s[cand]) == target) { found = 1; break; }
                            if (cand == lim) break;
                            cand--;
                        }
                        if (!found) { vm->bt_len--; goto backtrack; }
                    } else if (follow.op == OP_LIT && follow.b > 0) {
                        const uint8_t target = re->lit_pool[follow.a];
                        int found = 0;
                        for (;;) {
                            if (cand + follow.b <= ulen && s[cand] == target) { found = 1; break; }
                            if (cand == lim) break;
                            cand--;
                        }
                        if (!found) { vm->bt_len--; goto backtrack; }
                    } else if (follow.op == OP_LIT_ICASE && follow.b > 0) {
                        const uint8_t target = ch_re_ascii_lower(re->lit_pool[follow.a]);
                        int found = 0;
                        for (;;) {
                            if (cand + follow.b <= ulen && ch_re_ascii_lower(s[cand]) == target) { found = 1; break; }
                            if (cand == lim) break;
                            cand--;
                        }
                        if (!found) { vm->bt_len--; goto backtrack; }
                    } else if (follow.op == OP_CLASS) {
                        const uint64_t *fm = re->masks[follow.a].m;
                        int found = 0;
                        for (;;) {
                            if (cand < ulen && mask_test(fm, s[cand])) { found = 1; break; }
                            if (cand == lim) break;
                            cand--;
                        }
                        if (!found) { vm->bt_len--; goto backtrack; }
                    }
                }
            }
            pos = cand;
            if (cand > lim) {
                top->pos = cand - 1u;
            } else {
                vm->bt_len--;
            }
            break;
        }
        case BT_REP_LAZY_CLASS: {
            uint32_t p0 = top->pos;
            if (p0 < top->limit && mask_test(re->masks[top->aux16].m, s[p0])) {
                pos = p0 + 1u;
                pc = top->pc;
                if (pos < top->limit) top->pos = pos;
                else vm->bt_len--;
                break;
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_REP_LAZY_CHAR: {
            uint32_t p0 = top->pos;
            uint8_t ch = (uint8_t)top->aux16;
            uint8_t sc = (p0 < top->limit) ? (top->aux8 ? ch_re_ascii_lower(s[p0]) : s[p0]) : 0xFFu;
            if (p0 < top->limit && sc == ch) {
                pos = p0 + 1u;
                pc = top->pc;
                if (pos < top->limit) top->pos = pos;
                else vm->bt_len--;
                break;
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_REP_LAZY_DOT: {
            uint32_t p0 = top->pos;
            if (p0 < top->limit && (top->aux8 || !ch_re_is_line_term(s[p0]))) {
                pos = p0 + 1u;
                pc = top->pc;
                if (pos < top->limit) top->pos = pos;
                else vm->bt_len--;
                break;
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_LOOP_LAZY: {
            uint8_t lid = top->aux8;
            pc = top->pc;
            pos = top->pos;
            uint32_t next_cnt = top->limit;
            vm->bt_len--;
            if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
            if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
            vm->loop_cnt[lid] = (int32_t)next_cnt;
            vm->loop_pos[lid] = (int32_t)pos;
            break;
        }
        }
    }
}

/* ============================================================================
 * Thread-Safe Short-Subject Match Cache (4-Way LFU + Cold-Streak Bypass)
 * ============================================================================ */

#define CH_RE_SHORT_MAX_LEN 120u
#define CH_RE_SHORT_MAX_CAPS 12
#define CH_RE_SHORT_SLOTS 1024u
#define CH_RE_SHORT_COLD 128u

typedef struct {
    uint64_t re_id;
    uint16_t tag;
    uint8_t len;
    int8_t matched;
    uint8_t life;
    uint8_t pad[3];
    int8_t caps[CH_RE_SHORT_MAX_CAPS * 2];
    uint8_t key[CH_RE_SHORT_MAX_LEN];
} ChReShortEntry;

typedef struct {
    uint8_t misses[32];
    ChReShortEntry entries[CH_RE_SHORT_SLOTS];
} ChReShortCache;

#if defined(_MSC_VER) && !defined(__clang__)
static __declspec(thread) ChReShortCache *g_ch_re_short_tls = NULL;
#else
static _Thread_local ChReShortCache *g_ch_re_short_tls = NULL;
#endif

#if defined(_WIN32)
static INIT_ONCE g_ch_re_fls_once = INIT_ONCE_STATIC_INIT;
static DWORD g_ch_re_fls_idx = FLS_OUT_OF_INDEXES;
static void WINAPI ch_re_fls_free(PVOID ptr) {
    free(ptr);
}
static BOOL CALLBACK ch_re_fls_init(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    g_ch_re_fls_idx = FlsAlloc(ch_re_fls_free);
    return TRUE;
}
#else
static pthread_once_t g_ch_re_tls_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_ch_re_tls_key;
static int g_ch_re_tls_key_ok = 0;
static void ch_re_tls_free(void *ptr) {
    free(ptr);
}
static void ch_re_tls_init(void) {
    if (pthread_key_create(&g_ch_re_tls_key, ch_re_tls_free) == 0) {
        g_ch_re_tls_key_ok = 1;
    }
}
#endif

static ChReShortCache *ch_re_short_cache_alloc_slow(void) {
    ChReShortCache *c = (ChReShortCache *)calloc(1, sizeof(ChReShortCache));
    if (!c) return NULL;
#if defined(_WIN32)
    InitOnceExecuteOnce(&g_ch_re_fls_once, ch_re_fls_init, NULL, NULL);
    if (g_ch_re_fls_idx != FLS_OUT_OF_INDEXES) {
        FlsSetValue(g_ch_re_fls_idx, c);
    }
#else
    pthread_once(&g_ch_re_tls_once, ch_re_tls_init);
    if (g_ch_re_tls_key_ok) {
        pthread_setspecific(g_ch_re_tls_key, c);
    }
#endif
    g_ch_re_short_tls = c;
    return c;
}

static inline ChReShortCache *ch_re_short_cache_get(void) {
    ChReShortCache *c = g_ch_re_short_tls;
    if (__builtin_expect(c != NULL, 1)) return c;
    return ch_re_short_cache_alloc_slow();
}

static inline uint8_t *ch_re_short_streak(ChReShortCache *c, uint64_t re_id) {
    uint32_t h = (uint32_t)(re_id ^ (re_id >> 32)) * 0x9e3779b9u;
    return &c->misses[h >> 27];
}

static inline int ch_re_short_worth_probing(ChReShortCache *c, uint64_t re_id) {
    uint8_t *n = ch_re_short_streak(c, re_id);
    if (__builtin_expect(*n < CH_RE_SHORT_COLD, 1)) return 1;
    *n = (uint8_t)(CH_RE_SHORT_COLD | ((*n + 1u) & 15u));
    return *n == CH_RE_SHORT_COLD;
}

static __attribute__((always_inline)) inline uint32_t ch_re_short_hash(uint64_t re_id, uint16_t tag, const uint8_t *key, size_t len) {
    uint64_t h = re_id ^ ((uint64_t)tag * 0x9e3779b97f4a7c15ULL) ^ ((uint64_t)len << 48);
    size_t i = 0;
    while (i + 8u <= len) {
        uint64_t w;
        memcpy(&w, key + i, 8u);
        h = (h ^ w) * 0xbf58476d1ce4e5b9ULL;
        i += 8u;
    }
    if (i < len) {
        uint64_t tail = 0;
        memcpy(&tail, key + i, len - i);
        h = (h ^ tail) * 0x94d049bb133111ebULL;
    }
    h ^= h >> 31;
    return (uint32_t)(h ^ (h >> 32));
}

static __attribute__((always_inline)) inline int ch_re_short_lookup(
    ChReShortCache *c,
    uint64_t re_id,
    uint16_t tag,
    const uint8_t *key,
    uint8_t len,
    uint32_t hash,
    uint32_t *out_slot
) {
    uint32_t mixed = (hash ^ (uint32_t)len ^ ((uint32_t)tag << 3)) * 0x9e3779b9u;
    uint32_t choices[4];
    for (int k = 0; k < 4; k++) {
        choices[k] = (uint32_t)(((uint64_t)mixed * CH_RE_SHORT_SLOTS) >> 32);
        mixed = (mixed ^ ((mixed << 15) | (mixed >> 17))) * 0xab8379a5u;
    }
    uint32_t victim = choices[0];
    uint8_t score = 255u;
    for (int k = 0; k < 4; k++) {
        uint32_t idx = choices[k];
        ChReShortEntry *e = &c->entries[idx];
        if (e->re_id == re_id && e->tag == tag && e->len == len &&
            (len == 0u || ch_re_memeq_short(e->key, key, (size_t)len))) {
            uint8_t nl = (uint8_t)(e->life + 3u);
            e->life = nl > 16u ? 16u : nl;
            *ch_re_short_streak(c, re_id) = 0u;
            *out_slot = idx;
            return 1;
        }
        if (e->life < score) {
            score = e->life;
            victim = idx;
        }
    }
    if (score != 0u) {
        for (int k = 0; k < 4; k++) {
            ChReShortEntry *e = &c->entries[choices[k]];
            if (e->life > 0u) e->life--;
        }
    }
    uint8_t *st = ch_re_short_streak(c, re_id);
    if (*st < CH_RE_SHORT_COLD) (*st)++;
    *out_slot = victim;
    return 0;
}

static inline void ch_re_short_store(
    ChReShortCache *c,
    uint32_t slot,
    uint64_t re_id,
    uint16_t tag,
    const uint8_t *key,
    uint8_t len,
    int32_t matched,
    const int32_t *caps,
    int32_t num_captures
) {
    ChReShortEntry *e = &c->entries[slot];
    e->re_id = re_id;
    e->tag = tag;
    e->len = len;
    e->matched = (int8_t)matched;
    e->life = 2u;
    if (len > 0u) memcpy(e->key, key, len);
    if (matched == 1 && caps) {
        int32_t n = num_captures * 2;
        if (n > CH_RE_SHORT_MAX_CAPS * 2) n = CH_RE_SHORT_MAX_CAPS * 2;
        for (int32_t k = 0; k < n; k++) e->caps[k] = (int8_t)caps[k];
    }
}

/* ============================================================================
 * Public Exec / Test API
 * ============================================================================ */

int32_t ch_re_exec_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len,
    int32_t max_steps
) {
    if (!re) return -1;
    if (start_pos > input_len) return 0;
    if (input_len > (size_t)INT32_MAX) return -1;

    /* Tier 0 fast paths (literal, class+, lazy delimiter pair) */
    if (re->fast_kind != CH_RE_FAST_NONE) {
        int32_t ms = 0, me = 0;
        int32_t r = ch_re_exec_fast_tier0(re, input, input_len, start_pos, sticky, &ms, &me);
        if (r == 1 && out_caps) {
            if (out_caps_len >= 2) {
                out_caps[0] = ms;
                out_caps[1] = me;
            }
            if (re->fast_kind == CH_RE_FAST_LAZY_PAIR && re->fast_pair_has_cap && out_caps_len >= 4) {
                out_caps[2] = ms + 1;
                out_caps[3] = me - 1;
            }
        }
        return r;
    }
    if (re->linear) return ch_re_exec_linear(re, input, input_len, start_pos, sticky, out_caps, out_caps_len);

    /* Short-subject equivalence-class match cache (covers both Tier-1 DFA and Tier-2 VM) */
    int short_cache_active = 0;
    ChReShortCache *short_cache = NULL;
    uint32_t short_slot = 0;
    uint16_t short_tag = 0;
    uint8_t short_key_buf[CH_RE_SHORT_MAX_LEN];
    const uint8_t *short_key_ptr = input;
    if (input_len <= CH_RE_SHORT_MAX_LEN &&
        re->num_captures <= CH_RE_SHORT_MAX_CAPS &&
        (max_steps == 0 || max_steps == CH_RE_DEFAULT_MAX_STEPS)) {
        short_cache = ch_re_short_cache_get();
        if (short_cache && ch_re_short_worth_probing(short_cache, re->id)) {
            short_tag = (uint16_t)((start_pos << 2) | (sticky ? 1u : 0u));
            if (re->alphabet) {
                const uint8_t *alpha = re->alphabet;
                size_t i = 0u;
                for (; i + 4u <= input_len; i += 4u) {
                    short_key_buf[i] = alpha[input[i]];
                    short_key_buf[i + 1u] = alpha[input[i + 1u]];
                    short_key_buf[i + 2u] = alpha[input[i + 2u]];
                    short_key_buf[i + 3u] = alpha[input[i + 3u]];
                }
                for (; i < input_len; i++) {
                    short_key_buf[i] = alpha[input[i]];
                }
                short_key_ptr = short_key_buf;
            }
            uint32_t h = ch_re_short_hash(re->id, short_tag, short_key_ptr, input_len);
            if (ch_re_short_lookup(short_cache, re->id, short_tag, short_key_ptr, (uint8_t)input_len, h, &short_slot)) {
                const ChReShortEntry *e = &short_cache->entries[short_slot];
                if (e->matched == 1 && out_caps) {
                    int32_t n = re->num_captures * 2;
                    if (n > out_caps_len) n = out_caps_len;
                    for (int32_t k = 0; k < n; k++) out_caps[k] = (int32_t)e->caps[k];
                }
                return (int32_t)e->matched;
            }
            short_cache_active = 1;
        }
    }

    /* Quick NEON required-literal pre-check before DFA / Tier-2 search on longer non-anchored slices. */
    size_t dfa_search_start = start_pos;
    if (!sticky && !re->anchored_start && re->req_lit_len >= 2u &&
        !(re->dfa && re->dfa->anchored_start) &&
        !(re->bit_nfa && re->bit_nfa->anchored_start) &&
        (input_len - start_pos) >= 24u) {
        const uint8_t *hit = ch_re_find_lit(
            input + start_pos, input_len - start_pos,
            re->req_lit, re->req_lit_len, re->req_lit_icase
        );
        if (!hit) {
            if (short_cache_active) {
                ch_re_short_store(short_cache, short_slot, re->id, short_tag, short_key_ptr, (uint8_t)input_len, 0, NULL, re->num_captures);
            }
            return 0;
        }
        if (re->req_is_prefix) {
            dfa_search_start = (size_t)(hit - input);
        }
    }

    /* Tier 1 pure DFA / Tier 1b bit-parallel NFA fast path (exact_end && num_captures == 1) */
    if (re->dfa && re->dfa->exact_end && re->num_captures == 1) {
        int32_t ms = 0, me = 0;
        int32_t r = dfa_search(re->dfa, input, input_len, dfa_search_start, sticky, &ms, &me);
        if (short_cache_active && r >= 0) {
            int32_t dfa_caps[2] = { ms, me };
            ch_re_short_store(
                short_cache, short_slot, re->id, short_tag,
                short_key_ptr, (uint8_t)input_len, r,
                r == 1 ? dfa_caps : NULL, 1
            );
        }
        if (r == 1 && out_caps && out_caps_len >= 2) {
            out_caps[0] = ms;
            out_caps[1] = me;
        }
        return r;
    }
    if (re->bit_nfa && re->bit_nfa->exact_end && re->num_captures == 1) {
        int32_t ms = 0, me = 0;
        int32_t r = bit_nfa_search(re->bit_nfa, input, input_len, dfa_search_start, sticky, &ms, &me);
        if (short_cache_active && r >= 0) {
            int32_t bp_caps[2] = { ms, me };
            ch_re_short_store(
                short_cache, short_slot, re->id, short_tag,
                short_key_ptr, (uint8_t)input_len, r,
                r == 1 ? bp_caps : NULL, 1
            );
        }
        if (r == 1 && out_caps && out_caps_len >= 2) {
            out_caps[0] = ms;
            out_caps[1] = me;
        }
        return r;
    }

    /* Tier 1 DFA / Tier 1b bit-parallel NFA leftmost-start accelerator for multi-capture / non-exact-end patterns */
    size_t dfa_exact_start = 0;
    int has_dfa_start = 0;
    if (re->dfa && !sticky) {
        int32_t ms = 0;
        int32_t r = dfa_search(re->dfa, input, input_len, dfa_search_start, 0, &ms, NULL);
        if (r == 0) {
            if (short_cache_active) {
                ch_re_short_store(short_cache, short_slot, re->id, short_tag, short_key_ptr, (uint8_t)input_len, 0, NULL, re->num_captures);
            }
            return 0;
        }
        if (r == 1) {
            dfa_exact_start = (size_t)ms;
            has_dfa_start = 1;
        }
    } else if (re->bit_nfa && !sticky) {
        int32_t ms = 0;
        int32_t r = bit_nfa_search(re->bit_nfa, input, input_len, dfa_search_start, 0, &ms, NULL);
        if (r == 0) {
            if (short_cache_active) {
                ch_re_short_store(short_cache, short_slot, re->id, short_tag, short_key_ptr, (uint8_t)input_len, 0, NULL, re->num_captures);
            }
            return 0;
        }
        if (r == 1) {
            dfa_exact_start = (size_t)ms;
            has_dfa_start = 1;
        }
    }

    /* Quick pre-check: required literal must exist somewhere in remaining slice */
    if (!has_dfa_start && re->req_lit_len >= 2 && !re->req_is_prefix && !sticky) {
        if (!ch_re_find_lit(input + start_pos, input_len - start_pos, re->req_lit, re->req_lit_len, re->req_lit_icase)) {
            if (short_cache_active) {
                ch_re_short_store(short_cache, short_slot, re->id, short_tag, short_key_ptr, (uint8_t)input_len, 0, NULL, re->num_captures);
            }
            return 0;
        }
    }

    /* Tier 2 VM search */
    ChReVm vm;
    if (!vm_init(&vm, re->num_captures, max_steps)) return -1;
    int32_t result = 0;

    if (has_dfa_start) {
        vm_reset_caps(vm.caps, re->num_captures);
        result = vm_run(re, &vm, input, input_len, 0, (uint32_t)dfa_exact_start, 0, 1);
    } else if (re->anchored_start) {
        if (start_pos == 0) {
            result = vm_run(re, &vm, input, input_len, 0, 0, 0, 1);
        }
    } else if (sticky) {
        result = vm_run(re, &vm, input, input_len, 0, (uint32_t)start_pos, 0, 1);
    } else {
        size_t pos = start_pos;
        while (pos <= input_len) {
            if (re->anchored_line_start) {
                if (re->req_is_prefix && re->req_lit_len >= 2) {
                    while (pos + re->req_lit_len <= input_len) {
                        const uint8_t *hit = ch_re_find_lit(input + pos, input_len - pos, re->req_lit, re->req_lit_len, re->req_lit_icase);
                        if (!hit) { pos = input_len + 1; break; }
                        size_t cand = (size_t)(hit - input);
                        if (cand == 0 || ch_re_is_line_term(input[cand - 1])) {
                            pos = cand;
                            break;
                        }
                        pos = cand + 1;
                    }
                    if (pos + re->req_lit_len > input_len) break;
                } else {
                    while (pos > 0 && pos <= input_len && !ch_re_is_line_term(input[pos - 1])) {
                        const uint8_t *nl = (const uint8_t *)memchr(input + pos, '\n', input_len - pos);
                        const uint8_t *cr = (const uint8_t *)memchr(input + pos, '\r', input_len - pos);
                        const uint8_t *hit = NULL;
                        if (nl && cr) hit = nl < cr ? nl : cr;
                        else hit = nl ? nl : cr;
                        if (!hit) { pos = input_len + 1; break; }
                        pos = (size_t)(hit - input) + 1;
                    }
                    if (pos > input_len) break;
                }
            } else if (re->req_is_prefix && re->req_lit_len >= 2) {
                if (pos + re->req_lit_len > input_len) break;
                const uint8_t *hit = ch_re_find_lit(input + pos, input_len - pos, re->req_lit, re->req_lit_len, re->req_lit_icase);
                if (!hit) break;
                pos = (size_t)(hit - input);
            } else if (re->first_single_byte >= 0) {
                if (pos >= input_len) break;
                const uint8_t *hit = (const uint8_t *)memchr(input + pos, re->first_single_byte, input_len - pos);
                if (!hit) break;
                pos = (size_t)(hit - input);
            } else if (re->has_first_mask) {
                pos = ch_re_find_mask(re->first_mask, input, input_len, pos);
                if (pos >= input_len) break;
            }

            vm.bt_len = 0;
            vm.undo_len = 0;
            vm_reset_caps(vm.caps, re->num_captures);
            int32_t r = vm_run(re, &vm, input, input_len, 0, (uint32_t)pos, 0, 1);
            if (r != 0) {
                result = r;
                break;
            }
            pos++;
        }
    }

    if (short_cache_active && result >= 0) {
        ch_re_short_store(
            short_cache, short_slot, re->id, short_tag,
            short_key_ptr, (uint8_t)input_len, result,
            result == 1 ? vm.caps : NULL, re->num_captures
        );
    }
    if (result == 1 && out_caps) {
        int32_t copy_n = re->num_captures * 2;
        if (copy_n > out_caps_len) copy_n = out_caps_len;
        memcpy(out_caps, vm.caps, (size_t)copy_n * sizeof(int32_t));
    }
    vm_destroy(&vm);
    return result;
}

int32_t ch_re_test_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_start,
    int32_t *out_end,
    int32_t max_steps
) {
    if (!re) return -1;
    if (start_pos > input_len) return 0;

    /* Tier-0 direct fast path (avoids bouncing through ch_re_exec_ascii). */
    if (re->fast_kind != CH_RE_FAST_NONE) {
        int32_t ms = 0, me = 0;
        int32_t r = ch_re_exec_fast_tier0(re, input, input_len, start_pos, sticky, &ms, &me);
        if (r == 1) {
            if (out_start) *out_start = ms;
            if (out_end) *out_end = me;
        }
        return r;
    }
    if (re->linear) {
        int32_t span[2];
        const int32_t r = ch_re_exec_linear(re, input, input_len, start_pos, sticky, span, 2);
        if (r == 1) {
            if (out_start) *out_start = span[0];
            if (out_end) *out_end = span[1];
        }
        return r;
    }

    /* For non-global/non-sticky boolean test, DFA and bit-parallel NFA are exact even if exact_end == 0 or captures > 1! */
    if ((re->dfa || re->bit_nfa) && !sticky && !out_start && !out_end) {
        /* If start state accepts empty without needing EOF, every ASCII input matches at start_pos. */
        if (re->dfa) {
            if (dfa_bit_test(re->dfa->accept, 0) && (!re->dfa->anchored_start || start_pos == 0u)) {
                return 1;
            }
        } else if (re->bit_nfa->can_empty && (!re->bit_nfa->anchored_start || start_pos == 0u)) {
            return 1;
        }
        size_t test_start = start_pos;
        int anchored = re->dfa ? re->dfa->anchored_start : re->bit_nfa->anchored_start;
        if (!anchored && !re->anchored_start && re->req_lit_len >= 2u &&
            (input_len - start_pos) >= 24u) {
            const uint8_t *hit = ch_re_find_lit(
                input + start_pos, input_len - start_pos,
                re->req_lit, re->req_lit_len, re->req_lit_icase
            );
            if (!hit) return 0;
            if (re->req_is_prefix) test_start = (size_t)(hit - input);
        }
        if (input_len <= CH_RE_SHORT_MAX_LEN &&
            (max_steps == 0 || max_steps == CH_RE_DEFAULT_MAX_STEPS)) {
            ChReShortCache *sc = ch_re_short_cache_get();
            if (sc && ch_re_short_worth_probing(sc, re->id)) {
                uint16_t tag = (uint16_t)((start_pos << 2) | 2u);
                uint8_t kbuf[CH_RE_SHORT_MAX_LEN];
                const uint8_t *kptr = input;
                if (re->alphabet) {
                    const uint8_t *alpha = re->alphabet;
                    size_t i = 0u;
                    for (; i + 4u <= input_len; i += 4u) {
                        kbuf[i] = alpha[input[i]];
                        kbuf[i + 1u] = alpha[input[i + 1u]];
                        kbuf[i + 2u] = alpha[input[i + 2u]];
                        kbuf[i + 3u] = alpha[input[i + 3u]];
                    }
                    for (; i < input_len; i++) {
                        kbuf[i] = alpha[input[i]];
                    }
                    kptr = kbuf;
                }
                uint32_t h = ch_re_short_hash(re->id, tag, kptr, input_len);
                uint32_t slot = 0;
                if (ch_re_short_lookup(sc, re->id, tag, kptr, (uint8_t)input_len, h, &slot)) {
                    return (int32_t)sc->entries[slot].matched;
                }
                int32_t r = re->dfa
                    ? dfa_search(re->dfa, input, input_len, test_start, 0, NULL, NULL)
                    : bit_nfa_search(re->bit_nfa, input, input_len, test_start, 0, NULL, NULL);
                if (r >= 0) {
                    ch_re_short_store(sc, slot, re->id, tag, kptr, (uint8_t)input_len, r, NULL, 0);
                }
                return r;
            }
        }
        return re->dfa
            ? dfa_search(re->dfa, input, input_len, test_start, 0, NULL, NULL)
            : bit_nfa_search(re->bit_nfa, input, input_len, test_start, 0, NULL, NULL);
    }
    int32_t caps[2] = {-1, -1};
    int32_t r = ch_re_exec_ascii(re, input, input_len, start_pos, sticky, caps, 2, max_steps);
    if (r == 1) {
        if (out_start) *out_start = caps[0];
        if (out_end) *out_end = caps[1];
    }
    return r;
}

/* ============================================================================
 * Fast ASCII Global/Single Replace with ECMA-262 GetSubstitution
 * ============================================================================ */

typedef struct {
    uint8_t *buf;
    size_t len;
    size_t cap;
    int is_heap;
} ChReBuf;

static int buf_reserve(ChReBuf *b, size_t extra) {
    if (extra > SIZE_MAX - b->len) return 0;
    size_t need = b->len + extra;
    if (need <= b->cap) return 1;
    size_t ncap = b->cap ? b->cap * 2 : 256;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2) { ncap = need; break; }
        ncap *= 2;
    }
    uint8_t *nb;
    if (!b->is_heap) {
        nb = (uint8_t *)malloc(ncap);
        if (!nb) return 0;
        if (b->len > 0) memcpy(nb, b->buf, b->len);
        b->is_heap = 1;
    } else {
        nb = (uint8_t *)realloc(b->buf, ncap);
        if (!nb) return 0;
    }
    b->buf = nb;
    b->cap = ncap;
    return 1;
}

static inline int buf_append(ChReBuf *b, const uint8_t *src, size_t n) {
    if (n == 0) return 1;
    if (!buf_reserve(b, n)) return 0;
    memcpy(b->buf + b->len, src, n);
    b->len += n;
    return 1;
}

/* Append ECMA-262 GetSubstitution for ASCII replacement template */
static int buf_append_subst(
    ChReBuf *b,
    const uint8_t *input,
    size_t input_len,
    const int32_t *caps,
    int32_t num_caps,
    const uint8_t *rep,
    size_t rep_len
) {
    int32_t m0 = caps[0], m1 = caps[1];
    size_t i = 0;
    while (i < rep_len) {
        const uint8_t *d = (const uint8_t *)memchr(rep + i, '$', rep_len - i);
        if (!d) {
            return buf_append(b, rep + i, rep_len - i);
        }
        size_t dp = (size_t)(d - rep);
        if (dp > i && !buf_append(b, rep + i, dp - i)) return 0;
        if (dp + 1 >= rep_len) {
            return buf_append(b, rep + dp, 1);
        }
        uint8_t nx = rep[dp + 1];
        if (nx == '$') {
            uint8_t dollar = '$';
            if (!buf_append(b, &dollar, 1)) return 0;
            i = dp + 2;
        } else if (nx == '&') {
            if (!buf_append(b, input + m0, (size_t)(m1 - m0))) return 0;
            i = dp + 2;
        } else if (nx == '`') {
            if (!buf_append(b, input, (size_t)m0)) return 0;
            i = dp + 2;
        } else if (nx == '\'') {
            if (!buf_append(b, input + m1, input_len - (size_t)m1)) return 0;
            i = dp + 2;
        } else if (nx >= '0' && nx <= '9') {
            int32_t n1 = (int32_t)(nx - '0');
            int32_t n2 = -1;
            if (dp + 2 < rep_len && rep[dp + 2] >= '0' && rep[dp + 2] <= '9') {
                n2 = n1 * 10 + (int32_t)(rep[dp + 2] - '0');
            }
            int32_t max_group = num_caps - 1;
            if (n2 >= 1 && n2 <= max_group) {
                int32_t cs = caps[n2 * 2], ce = caps[n2 * 2 + 1];
                if (cs >= 0 && ce > cs && !buf_append(b, input + cs, (size_t)(ce - cs))) return 0;
                i = dp + 3;
            } else if (n1 >= 1 && n1 <= max_group) {
                int32_t cs = caps[n1 * 2], ce = caps[n1 * 2 + 1];
                if (cs >= 0 && ce > cs && !buf_append(b, input + cs, (size_t)(ce - cs))) return 0;
                i = dp + 2;
            } else {
                uint8_t dollar = '$';
                if (!buf_append(b, &dollar, 1)) return 0;
                i = dp + 1;
            }
        } else {
            uint8_t dollar = '$';
            if (!buf_append(b, &dollar, 1)) return 0;
            i = dp + 1;
        }
    }
    return 1;
}

int32_t ch_re_replace_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t global,
    int32_t sticky,
    const uint8_t *replacement,
    size_t replacement_len,
    uint8_t *inline_buf,
    size_t inline_cap,
    uint8_t **out_buf,
    size_t *out_len,
    int32_t *out_heap,
    int32_t *out_matched,
    int32_t *out_last_index,
    int32_t max_steps
) {
    *out_buf = NULL;
    *out_len = 0;
    *out_heap = 0;
    *out_matched = 0;
    if (out_last_index) *out_last_index = 0;

    if (!re) return -1;
    if (start_pos > input_len) return 0;

    int has_dollar = (replacement_len > 0 && memchr(replacement, '$', replacement_len) != NULL);
    if (has_dollar && re->num_captures > CH_RE_MAX_CAPTURES) return -1;

    /* Tier-0 / Tier-1 direct ASCII /g replace loops when replacement has no '$' substitutions. */
    if (!has_dollar && global && !sticky) {
        if (re->fast_kind == CH_RE_FAST_TRIM && replacement_len == 0u) {
            const uint64_t *m = re->masks[re->fast_class_idx].m;
            size_t lead = ch_re_skip_mask(m, input, input_len, 0u);
            size_t tail = input_len;
            while (tail > lead && mask_test(m, input[tail - 1u])) tail--;
            if (re->fast_class_min >= 1u && lead == 0u && tail == input_len) {
                return 0;
            }
            size_t nlen = tail - lead;
            ChReBuf trim_out = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            if (nlen > 0u && !buf_append(&trim_out, input + lead, nlen)) {
                if (trim_out.is_heap) free(trim_out.buf);
                return -1;
            }
            *out_buf = trim_out.buf;
            *out_len = trim_out.len;
            *out_heap = trim_out.is_heap;
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_NONE && !re->anchored_start &&
            re->req_lit_len >= 2u && input_len >= 24u &&
            !(re->dfa && re->dfa->anchored_start) &&
            !(re->bit_nfa && re->bit_nfa->anchored_start)) {
            if (!ch_re_find_lit(input, input_len, re->req_lit, re->req_lit_len, re->req_lit_icase)) {
                return 0;
            }
        }
        if ((re->fast_kind == CH_RE_FAST_LITERAL || re->fast_kind == CH_RE_FAST_LITERAL_ICASE) &&
            !re->fast_bol && !re->fast_eol && !re->fast_wb_start && !re->fast_wb_end) {
            const int ic = (re->fast_kind == CH_RE_FAST_LITERAL_ICASE);
            const uint8_t *lit = re->lit_pool + re->fast_lit_off;
            const size_t llen = re->fast_lit_len;
            const uint8_t *hit = (llen <= input_len) ? ch_re_find_lit(input, input_len, lit, llen, ic) : NULL;
            if (!hit) return 0;
            ChReBuf lout = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            size_t next_copy = 0u;
            while (hit != NULL) {
                size_t m0 = (size_t)(hit - input);
                if (m0 > next_copy && !buf_append(&lout, input + next_copy, m0 - next_copy)) {
                    if (lout.is_heap) free(lout.buf);
                    return -1;
                }
                if (replacement_len > 0u && !buf_append(&lout, replacement, replacement_len)) {
                    if (lout.is_heap) free(lout.buf);
                    return -1;
                }
                next_copy = m0 + llen;
                if (next_copy + llen > input_len) break;
                hit = ch_re_find_lit(input + next_copy, input_len - next_copy, lit, llen, ic);
            }
            if (next_copy < input_len && !buf_append(&lout, input + next_copy, input_len - next_copy)) {
                if (lout.is_heap) free(lout.buf);
                return -1;
            }
            *out_buf = lout.buf;
            *out_len = lout.len;
            *out_heap = lout.is_heap;
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_NONE &&
            ((re->dfa && re->dfa->exact_end) || (re->bit_nfa && re->bit_nfa->exact_end))) {
            const ChRegexDfa *dfa = re->dfa;
            const ChRegexBitNfa *bp = re->bit_nfa;
            int32_t m0 = 0, m1 = 0;
            int32_t r = dfa
                ? dfa_search(dfa, input, input_len, 0u, 0, &m0, &m1)
                : bit_nfa_search(bp, input, input_len, 0u, 0, &m0, &m1);
            if (r < 0) return -1;
            if (r == 0) return 0;
            ChReBuf dout = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            size_t next_copy = 0u;
            for (;;) {
                size_t s0 = (size_t)m0, s1 = (size_t)m1;
                if (s0 >= next_copy) {
                    if (s0 > next_copy && !buf_append(&dout, input + next_copy, s0 - next_copy)) {
                        if (dout.is_heap) free(dout.buf);
                        return -1;
                    }
                    if (replacement_len > 0u && !buf_append(&dout, replacement, replacement_len)) {
                        if (dout.is_heap) free(dout.buf);
                        return -1;
                    }
                    next_copy = s1;
                }
                size_t next_pos = (s1 == s0) ? (s0 + 1u) : s1;
                if (next_pos > input_len) break;
                r = dfa
                    ? dfa_search(dfa, input, input_len, next_pos, 0, &m0, &m1)
                    : bit_nfa_search(bp, input, input_len, next_pos, 0, &m0, &m1);
                if (r < 0) {
                    if (dout.is_heap) free(dout.buf);
                    return -1;
                }
                if (r == 0) break;
            }
            if (next_copy < input_len && !buf_append(&dout, input + next_copy, input_len - next_copy)) {
                if (dout.is_heap) free(dout.buf);
                return -1;
            }
            *out_buf = dout.buf;
            *out_len = dout.len;
            *out_heap = dout.is_heap;
            *out_matched = 1;
            return 0;
        }
    }

    int32_t caps[CH_RE_MAX_CAPTURES * 2];
    int32_t caps_needed = has_dollar ? (re->num_captures * 2) : 2;

    ChReBuf out;
    out.buf = inline_buf;
    out.len = 0;
    out.cap = inline_buf ? inline_cap : 0;
    out.is_heap = 0;

    size_t search_pos = global ? 0 : start_pos;
    size_t next_copy = 0;
    int matched_any = 0;

    for (;;) {
        int32_t r = ch_re_exec_ascii(re, input, input_len, search_pos, sticky, caps, caps_needed, max_steps);
        if (r < 0) {
            if (out.is_heap) free(out.buf);
            return -1;
        }
        if (r == 0) break;

        matched_any = 1;
        size_t m0 = (size_t)caps[0];
        size_t m1 = (size_t)caps[1];

        if (m0 >= next_copy) {
            if (m0 > next_copy && !buf_append(&out, input + next_copy, m0 - next_copy)) {
                if (out.is_heap) free(out.buf);
                return -1;
            }
            if (has_dollar) {
                if (!buf_append_subst(&out, input, input_len, caps, re->num_captures, replacement, replacement_len)) {
                    if (out.is_heap) free(out.buf);
                    return -1;
                }
            } else if (replacement_len > 0) {
                if (!buf_append(&out, replacement, replacement_len)) {
                    if (out.is_heap) free(out.buf);
                    return -1;
                }
            }
            next_copy = m1;
        }

        if (!global) {
            if (sticky && out_last_index) *out_last_index = (int32_t)m1;
            break;
        }
        if (m1 == m0) {
            search_pos = m0 + 1;
            if (search_pos > input_len) break;
        } else {
            search_pos = m1;
        }
    }

    if (!matched_any) {
        if (out.is_heap) free(out.buf);
        return 0;
    }

    if (next_copy < input_len) {
        if (!buf_append(&out, input + next_copy, input_len - next_copy)) {
            if (out.is_heap) free(out.buf);
            return -1;
        }
    }

    *out_buf = out.buf;
    *out_len = out.len;
    *out_heap = out.is_heap;
    *out_matched = 1;
    return 0;
}

int32_t ch_re_replace_discard_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t global,
    int32_t sticky,
    size_t replacement_len,
    size_t *out_len,
    int32_t *out_matched,
    int32_t *out_last_index,
    int32_t max_steps
) {
    *out_len = 0;
    *out_matched = 0;
    if (out_last_index) *out_last_index = 0;

    if (!re) return -1;
    if (start_pos > input_len) return 0;

    /* Direct Tier-0 / Tier-1 discard paths (avoid per-match ch_re_exec_ascii re-entry in /g loops). */
    if (global && !sticky) {
        if (re->fast_kind == CH_RE_FAST_TRIM && replacement_len == 0u) {
            const uint64_t *m = re->masks[re->fast_class_idx].m;
            size_t lead = ch_re_skip_mask(m, input, input_len, 0u);
            size_t tail = input_len;
            while (tail > lead && mask_test(m, input[tail - 1u])) tail--;
            if (re->fast_class_min >= 1u && lead == 0u && tail == input_len) {
                return 0;
            }
            *out_len = tail - lead;
            *out_matched = 1;
            return 0;
        }
        if ((re->fast_kind == CH_RE_FAST_LITERAL || re->fast_kind == CH_RE_FAST_LITERAL_ICASE) &&
            !re->fast_bol && !re->fast_eol) {
            const int ic = (re->fast_kind == CH_RE_FAST_LITERAL_ICASE);
            const uint8_t *lit = re->lit_pool + re->fast_lit_off;
            const size_t llen = re->fast_lit_len;
            uint64_t matches = 0u;
            if (!re->fast_wb_start && !re->fast_wb_end) {
                matches = ch_re_count_lit(input, input_len, lit, llen, ic);
            } else {
                size_t pos = 0u;
                while (pos + llen <= input_len) {
                    const uint8_t *hit = ch_re_find_lit(input + pos, input_len - pos, lit, llen, ic);
                    if (!hit) break;
                    size_t p = (size_t)(hit - input);
                    int ok = 1;
                    if (re->fast_wb_start) {
                        int lw = (p > 0u) && ch_re_is_word(input[p - 1u]);
                        int rw = ch_re_is_word(input[p]);
                        if (lw == rw) ok = 0;
                    }
                    if (ok && re->fast_wb_end) {
                        size_t e = p + llen;
                        int lw = ch_re_is_word(input[e - 1u]);
                        int rw = (e < input_len) && ch_re_is_word(input[e]);
                        if (lw == rw) ok = 0;
                    }
                    if (ok) {
                        matches++;
                        pos = p + llen;
                    } else {
                        pos = p + 1u;
                    }
                }
            }
            if (matches == 0u) return 0;
            uint64_t kept = (uint64_t)input_len - matches * (uint64_t)llen;
            uint64_t added = matches * (uint64_t)replacement_len;
            if (replacement_len > 0u && (added / (uint64_t)replacement_len != matches || kept + added > 0x0fffffffu)) {
                return -1;
            }
            *out_len = (size_t)(kept + added);
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_CLASS_PLUS && !re->fast_wb_start && re->fast_class_min == 1u) {
            const uint64_t *m = re->masks[re->fast_class_idx].m;
            if (re->fast_class_max == CH_RE_INF) {
                size_t pos = 0u;
                size_t next_copy = 0u;
                uint64_t total_len = 0u;
                int matched_any = 0;
                while (pos < input_len) {
                    pos = ch_re_find_mask(m, input, input_len, pos);
                    if (pos >= input_len) break;
                    size_t end = ch_re_skip_mask(m, input, input_len, pos + 1u);
                    matched_any = 1;
                    total_len += (uint64_t)(pos - next_copy) + (uint64_t)replacement_len;
                    if (total_len > 0x0fffffffu) return -1;
                    next_copy = end;
                    pos = end;
                }
                if (!matched_any) return 0;
                total_len += (uint64_t)(input_len - next_copy);
                if (total_len > 0x0fffffffu) return -1;
                *out_len = (size_t)total_len;
                *out_matched = 1;
                return 0;
            }
            if (re->fast_class_max == 1u) {
                size_t pos = 0u;
                uint64_t matches = 0u;
                while (pos < input_len) {
                    pos = ch_re_find_mask(m, input, input_len, pos);
                    if (pos >= input_len) break;
                    matches++;
                    pos++;
                }
                if (matches == 0u) return 0;
                uint64_t kept = (uint64_t)input_len - matches;
                uint64_t added = matches * (uint64_t)replacement_len;
                if (replacement_len > 0u && (added / (uint64_t)replacement_len != matches || kept + added > 0x0fffffffu)) {
                    return -1;
                }
                *out_len = (size_t)(kept + added);
                *out_matched = 1;
                return 0;
            }
        }
        if (re->fast_kind == CH_RE_FAST_LAZY_PAIR) {
            const uint8_t d = re->fast_pair_delim;
            size_t pos = 0u;
            size_t next_copy = 0u;
            uint64_t total_len = 0u;
            int matched_any = 0;
            while (pos + 1u < input_len) {
                const uint8_t *open = (const uint8_t *)memchr(input + pos, d, input_len - pos);
                if (!open) break;
                size_t op = (size_t)(open - input);
                if (op + 1u >= input_len) break;
                const uint8_t *close = (const uint8_t *)memchr(input + op + 1u, d, input_len - op - 1u);
                if (!close) break;
                size_t end = (size_t)(close - input) + 1u;
                matched_any = 1;
                total_len += (uint64_t)(op - next_copy) + (uint64_t)replacement_len;
                if (total_len > 0x0fffffffu) return -1;
                next_copy = end;
                pos = end;
            }
            if (!matched_any) return 0;
            total_len += (uint64_t)(input_len - next_copy);
            if (total_len > 0x0fffffffu) return -1;
            *out_len = (size_t)total_len;
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_NONE && !re->anchored_start &&
            re->req_lit_len >= 2u && input_len >= 24u &&
            !(re->dfa && re->dfa->anchored_start) &&
            !(re->bit_nfa && re->bit_nfa->anchored_start)) {
            if (!ch_re_find_lit(input, input_len, re->req_lit, re->req_lit_len, re->req_lit_icase)) {
                return 0;
            }
        }
        if (re->fast_kind == CH_RE_FAST_NONE &&
            ((re->dfa && re->dfa->exact_end) || (re->bit_nfa && re->bit_nfa->exact_end))) {
            const ChRegexDfa *dfa = re->dfa;
            const ChRegexBitNfa *bp = re->bit_nfa;
            size_t search_pos = 0u;
            size_t next_copy = 0u;
            uint64_t total_len = 0u;
            int matched_any = 0;
            for (;;) {
                int32_t m0 = 0, m1 = 0;
                int32_t r = dfa
                    ? dfa_search(dfa, input, input_len, search_pos, 0, &m0, &m1)
                    : bit_nfa_search(bp, input, input_len, search_pos, 0, &m0, &m1);
                if (r < 0) return -1;
                if (r == 0) break;
                matched_any = 1;
                size_t s0 = (size_t)m0, s1 = (size_t)m1;
                if (s0 >= next_copy) {
                    total_len += (uint64_t)(s0 - next_copy) + (uint64_t)replacement_len;
                    if (total_len > 0x0fffffffu) return -1;
                    next_copy = s1;
                }
                if (s1 == s0) {
                    search_pos = s0 + 1u;
                    if (search_pos > input_len) break;
                } else {
                    search_pos = s1;
                }
            }
            if (!matched_any) return 0;
            total_len += (uint64_t)(input_len - next_copy);
            if (total_len > 0x0fffffffu) return -1;
            *out_len = (size_t)total_len;
            *out_matched = 1;
            return 0;
        }
    }

    int32_t caps[2];
    size_t search_pos = global ? 0 : start_pos;
    size_t next_copy = 0;
    uint64_t total_len = 0;
    int matched_any = 0;

    for (;;) {
        int32_t r = ch_re_exec_ascii(re, input, input_len, search_pos, sticky, caps, 2, max_steps);
        if (r < 0) return -1;
        if (r == 0) break;

        matched_any = 1;
        size_t m0 = (size_t)caps[0];
        size_t m1 = (size_t)caps[1];

        if (m0 >= next_copy) {
            total_len += (uint64_t)(m0 - next_copy) + (uint64_t)replacement_len;
            if (total_len > 0x0fffffffu) return -1;
            next_copy = m1;
        }

        if (!global) {
            if (sticky && out_last_index) *out_last_index = (int32_t)m1;
            break;
        }
        if (m1 == m0) {
            search_pos = m0 + 1;
            if (search_pos > input_len) break;
        } else {
            search_pos = m1;
        }
    }

    if (!matched_any) return 0;
    if (next_copy < input_len) {
        total_len += (uint64_t)(input_len - next_copy);
        if (total_len > 0x0fffffffu) return -1;
    }
    *out_len = (size_t)total_len;
    *out_matched = 1;
    return 0;
}

/* ============================================================================
 * BMP WTF-8 Bytecode VM & Replace (for non-ASCII UTF-8 strings with ASCII regex)
 * ============================================================================ */

static inline int ch_re_is_unicode_space(uint32_t cp) {
    return cp == 0x00A0u || cp == 0x1680u ||
           (cp >= 0x2000u && cp <= 0x200Au) ||
           cp == 0x2028u || cp == 0x2029u ||
           cp == 0x202Fu || cp == 0x205Fu ||
           cp == 0x3000u || cp == 0xFEFFu;
}

static inline int ch_re_is_unicode_line_term(uint32_t cp) {
    return cp == '\n' || cp == '\r' || cp == 0x2028u || cp == 0x2029u;
}

/* Decode one BMP WTF-8 character at s[pos..len). Returns byte length 1..3, or -1 for 4-byte astral. */
static inline int ch_re_decode_bmp_wtf8(const uint8_t *s, size_t len, size_t pos, uint32_t *out_cp) {
    uint8_t b0 = s[pos];
    if (b0 < 0x80u) { *out_cp = b0; return 1; }
    if (b0 < 0xE0u) {
        if (pos + 2u > len) return -1;
        *out_cp = ((uint32_t)(b0 & 0x1Fu) << 6u) | (uint32_t)(s[pos + 1u] & 0x3Fu);
        return 2;
    }
    if (b0 < 0xF0u) {
        if (pos + 3u > len) return -1;
        *out_cp = ((uint32_t)(b0 & 0x0Fu) << 12u) |
                  ((uint32_t)(s[pos + 1u] & 0x3Fu) << 6u) |
                  (uint32_t)(s[pos + 2u] & 0x3Fu);
        return 3;
    }
    return -1;
}

static inline int ch_re_prev_bmp_wtf8(const uint8_t *s, size_t pos, uint32_t *out_cp) {
    if (pos == 0) return 0;
    uint8_t b = s[pos - 1u];
    if (b < 0x80u) { *out_cp = b; return 1; }
    size_t p = pos - 1u;
    while (p > 0 && (s[p] & 0xC0u) == 0x80u) p--;
    return ch_re_decode_bmp_wtf8(s, pos, p, out_cp);
}

static inline int ch_re_mask_test_ranges(const ReMask *rm, uint32_t cu) {
    uint32_t lo = 0u, hi = rm->range_count;
    while (lo < hi) {
        const uint32_t mid = (lo + hi) / 2u;
        if (cu > rm->ranges[mid].hi) lo = mid + 1u;
        else hi = mid;
    }
    return lo < rm->range_count && cu >= rm->ranges[lo].lo;
}

static inline int ch_re_mask_test_non_ascii(const ReMask *rm, uint32_t cp) {
    switch (rm->non_ascii_mode) {
    case RE_NA_NONE: return 0;
    case RE_NA_ALL: return 1;
    case RE_NA_SPACE: return ch_re_is_unicode_space(cp);
    case RE_NA_NOT_SPACE: return !ch_re_is_unicode_space(cp);
    case RE_NA_RANGES: return ch_re_mask_test_ranges(rm, cp);
    default: return -1;
    }
}

static inline int ch_re_mask_test_wtf8(const ReMask *rm, const uint8_t *s, size_t len, size_t pos, int *out_blen) {
    uint8_t b0 = s[pos];
    if (b0 < 0x80u) {
        *out_blen = 1;
        return mask_test(rm->m, b0);
    }
    uint32_t cp = 0;
    int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
    if (blen < 0) return -1;
    *out_blen = blen;
    return ch_re_mask_test_non_ascii(rm, cp);
}

static inline uint32_t ch_re_step_back_utf8(const uint8_t *s, uint32_t pos, uint32_t limit) {
    if (pos <= limit) return limit;
    pos--;
    while (pos > limit && (s[pos] & 0xC0u) == 0x80u) pos--;
    return pos;
}

/* Moves *lead and *tail to the first and the last character that the class does not have, for
 * /^c+|c+$/g on a WTF-8 subject. Returns 0 for a class that needs ICU. */
static int ch_re_trim_wtf8(const ReMask *rm, const uint8_t *s, size_t len, size_t *lead, size_t *tail) {
    if (rm->non_ascii_mode > 3u) return 0;
    /* A code point of 4 bytes is not a space character. */
    const int has_astral = rm->non_ascii_mode == 1u || rm->non_ascii_mode == 3u;
    size_t from = 0u, to = len;
    while ((from = ch_re_skip_mask(rm->m, s, len, from)) < len && s[from] >= 0x80u) {
        uint32_t cp = 0;
        const int size = ch_re_decode_bmp_wtf8(s, len, from, &cp);
        if (size < 0 ? !has_astral : !ch_re_mask_test_non_ascii(rm, cp)) break;
        from += size < 0 ? 4u : (size_t)size;
    }
    for (;;) {
        while (to > from && mask_test(rm->m, s[to - 1u])) to--;
        if (to == from || s[to - 1u] < 0x80u) break;
        uint32_t cp = 0;
        const int size = ch_re_prev_bmp_wtf8(s, to, &cp);
        if (size < 0 ? !has_astral : !ch_re_mask_test_non_ascii(rm, cp)) break;
        to -= size < 0 ? 4u : (size_t)size;
    }
    *lead = from;
    *tail = to;
    return 1;
}

static int32_t vm_run_utf8(
    const ChRegex *re,
    ChReVm *vm,
    const uint8_t *s,
    size_t len,
    uint32_t entry_pc,
    uint32_t start_pos,
    uint32_t bt_floor
) {
    const ChReInsn *code = re->code;
    uint32_t pc = entry_pc;
    uint32_t pos = start_pos;
    uint32_t ulen = (uint32_t)len;

    for (;;) {
        ChReInsn ins = code[pc++];
        switch ((ChReOp)ins.op) {
        case OP_MATCH:
        case OP_LOOK_MATCH:
            return 1;

        case OP_FAIL:
            goto backtrack;

        case OP_CHAR:
            if (pos >= ulen || s[pos] != (uint8_t)ins.a) goto backtrack;
            pos++;
            break;

        case OP_CHAR_ICASE:
            if (pos >= ulen || s[pos] >= 0x80u || ch_re_ascii_lower(s[pos]) != (uint8_t)ins.a) goto backtrack;
            pos++;
            break;

        case OP_LIT:
            if (pos + ins.b > ulen || memcmp(s + pos, re->lit_pool + ins.a, ins.b) != 0) goto backtrack;
            pos += ins.b;
            break;

        case OP_LIT_ICASE:
            if (pos + ins.b > ulen || !ch_re_memeq_icase(s + pos, re->lit_pool + ins.a, ins.b)) goto backtrack;
            pos += ins.b;
            break;

        case OP_DOT: {
            if (pos >= ulen) goto backtrack;
            uint8_t b0 = s[pos];
            if (b0 < 0x80u) {
                if (ch_re_is_line_term(b0)) goto backtrack;
                pos++;
            } else {
                uint32_t cp = 0;
                int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
                if (blen < 0) return -1;
                if (ch_re_is_unicode_line_term(cp)) goto backtrack;
                pos += (uint32_t)blen;
            }
            break;
        }

        case OP_ANY: {
            if (pos >= ulen) goto backtrack;
            uint8_t b0 = s[pos];
            if (b0 < 0x80u) {
                pos++;
            } else {
                uint32_t cp = 0;
                int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
                if (blen < 0) return -1;
                pos += (uint32_t)blen;
            }
            break;
        }

        case OP_CLASS: {
            if (pos >= ulen) goto backtrack;
            int blen = 0;
            int hit = ch_re_mask_test_wtf8(&re->masks[ins.a], s, len, pos, &blen);
            if (hit < 0) return -1;
            if (!hit) goto backtrack;
            pos += (uint32_t)blen;
            break;
        }

        case OP_BOL: {
            if (pos != 0) {
                if (!ins.a) goto backtrack;
                uint32_t prev_cp = 0;
                int pbl = ch_re_prev_bmp_wtf8(s, pos, &prev_cp);
                if (pbl < 0) return -1;
                if (!ch_re_is_unicode_line_term(prev_cp)) goto backtrack;
            }
            break;
        }

        case OP_EOL: {
            if (pos != ulen) {
                if (!ins.a) goto backtrack;
                uint32_t cur_cp = 0;
                int cbl = ch_re_decode_bmp_wtf8(s, len, pos, &cur_cp);
                if (cbl < 0) return -1;
                if (!ch_re_is_unicode_line_term(cur_cp)) goto backtrack;
            }
            break;
        }

        case OP_WB: {
            int lw = (pos > 0) && ch_re_is_word(s[pos - 1u]);
            int rw = (pos < ulen) && ch_re_is_word(s[pos]);
            if (lw == rw) goto backtrack;
            break;
        }

        case OP_NWB: {
            int lw = (pos > 0) && ch_re_is_word(s[pos - 1u]);
            int rw = (pos < ulen) && ch_re_is_word(s[pos]);
            if (lw != rw) goto backtrack;
            break;
        }

        case OP_JUMP:
            pc = ins.a;
            break;

        case OP_SPLIT: {
            if (--vm->steps_left <= 0) return -1;
            ChReBt e;
            e.kind = BT_SPLIT;
            e.aux8 = 0;
            e.aux16 = 0;
            e.pc = ins.b;
            e.pos = pos;
            e.limit = 0;
            e.undo_mark = vm->undo_len;
            if (!vm_push_bt(vm, e)) return -1;
            pc = ins.a;
            break;
        }

        case OP_SAVE: {
            uint16_t slot = (uint16_t)ins.a;
            int32_t oldv = vm->caps[slot];
            if (oldv != (int32_t)pos) {
                if (!vm_push_undo(vm, UNDO_CAP, slot, oldv)) return -1;
                vm->caps[slot] = (int32_t)pos;
            }
            break;
        }

        case OP_CLEAR_CAPS: {
            for (uint32_t g = ins.a; g <= ins.b; g++) {
                uint16_t s0 = (uint16_t)(g * 2u);
                uint16_t s1 = (uint16_t)(g * 2u + 1u);
                if (vm->caps[s0] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s0, vm->caps[s0])) return -1;
                    vm->caps[s0] = -1;
                }
                if (vm->caps[s1] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s1, vm->caps[s1])) return -1;
                    vm->caps[s1] = -1;
                }
            }
            break;
        }

        case OP_BACKREF: {
            int32_t cs = -1, ce = -1;
            if (ins.c == 0) {
                uint32_t g = ins.a;
                if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                    cs = vm->caps[g * 2u];
                    ce = vm->caps[g * 2u + 1u];
                }
            } else {
                uint32_t mask = ins.a;
                while (mask) {
                    uint32_t g = (uint32_t)__builtin_ctz(mask);
                    mask &= mask - 1u;
                    if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                        cs = vm->caps[g * 2u];
                        ce = vm->caps[g * 2u + 1u];
                        break;
                    }
                }
            }
            if (cs < 0 || ce < 0) break;
            uint32_t clen = (uint32_t)(ce - cs);
            if (pos + clen > ulen) goto backtrack;
            if (ins.b) {
                /* ASCII icase backref; bail if capture contains non-ASCII */
                for (uint32_t i = 0; i < clen; i++) {
                    if (s[(uint32_t)cs + i] >= 0x80u || s[pos + i] >= 0x80u) return -1;
                    if (ch_re_ascii_lower(s[pos + i]) != ch_re_ascii_lower(s[(uint32_t)cs + i])) goto backtrack;
                }
            } else {
                if (clen > 0 && memcmp(s + pos, s + cs, clen) != 0) goto backtrack;
            }
            pos += clen;
            break;
        }

        case OP_LOOKAHEAD: {
            if (vm->look_depth >= CH_RE_MAX_LOOKAHEAD_DEPTH) return -1;
            uint32_t save_bt = vm->bt_len;
            uint32_t save_undo = vm->undo_len;
            vm->look_depth++;
            int32_t r = vm_run_utf8(re, vm, s, len, ins.a, pos, save_bt);
            vm->look_depth--;
            vm->bt_len = save_bt;
            if (r < 0) return -1;
            if (ins.b) {
                if (!r) { vm_rollback_undo(vm, save_undo); goto backtrack; }
            } else {
                vm_rollback_undo(vm, save_undo);
                if (r) goto backtrack;
            }
            break;
        }

        case OP_LOOKBEHIND:
            return -1;

        case OP_REP_CLASS_GREEDY: {
            const ReMask *rm = &re->masks[ins.a];
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t cnt = 0;
            uint32_t min_pos = pos;
            while (pos < ulen && cnt < maxr) {
                uint8_t b0 = s[pos];
                if (b0 < 0x80u) {
                    if (!mask_test(rm->m, b0)) break;
                    pos++;
                } else {
                    uint32_t cp = 0;
                    int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
                    if (blen < 0) return -1;
                    int hit = ch_re_mask_test_non_ascii(rm, cp);
                    if (hit < 0) return -1;
                    if (!hit) break;
                    pos += (uint32_t)blen;
                }
                cnt++;
                if (cnt == minr) min_pos = pos;
            }
            if (cnt < minr) goto backtrack;
            if (cnt > minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = ch_re_step_back_utf8(s, pos, min_pos);
                e.limit = min_pos;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CLASS_LAZY: {
            const ReMask *rm = &re->masks[ins.a];
            uint32_t minr = ins.b, maxr = ins.c;
            for (uint32_t k = 0; k < minr; k++) {
                if (pos >= ulen) goto backtrack;
                int blen = 0;
                int hit = ch_re_mask_test_wtf8(rm, s, len, pos, &blen);
                if (hit < 0) return -1;
                if (!hit) goto backtrack;
                pos += (uint32_t)blen;
            }
            if (pos < ulen && maxr > minr) {
                ChReBt e;
                e.kind = BT_REP_LAZY_CLASS;
                e.aux8 = 0;
                e.aux16 = (uint16_t)ins.a;
                e.pc = pc;
                e.pos = pos;
                e.limit = (maxr == CH_RE_INF) ? CH_RE_INF : (maxr - minr);
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CHAR_GREEDY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            int ic = (ins.a >> 8u) != 0;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - pos) ? ulen : (pos + maxr);
            if (ic) {
                while (pos < lim && s[pos] < 0x80u && ch_re_ascii_lower(s[pos]) == ch) pos++;
            } else {
                while (pos < lim && s[pos] == ch) pos++;
            }
            if (pos - start < minr) goto backtrack;
            if (pos > start + minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = start + minr;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CHAR_LAZY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            int ic = (ins.a >> 8u) != 0;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start = pos;
            if (minr > ulen - pos) goto backtrack;
            for (uint32_t k = 0; k < minr; k++) {
                uint8_t b0 = s[pos];
                uint8_t sc = (ic && b0 < 0x80u) ? ch_re_ascii_lower(b0) : b0;
                if (sc != ch) goto backtrack;
                pos++;
            }
            uint32_t lim = (maxr == CH_RE_INF || maxr > ulen - start) ? ulen : (start + maxr);
            if (pos < lim) {
                ChReBt e;
                e.kind = BT_REP_LAZY_CHAR;
                e.aux8 = (uint8_t)ic;
                e.aux16 = ch;
                e.pc = pc;
                e.pos = pos;
                e.limit = lim;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_DOT_GREEDY: {
            int dotall = (ins.a != 0);
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t cnt = 0;
            uint32_t min_pos = pos;
            while (pos < ulen && cnt < maxr) {
                uint8_t b0 = s[pos];
                if (b0 < 0x80u) {
                    if (!dotall && ch_re_is_line_term(b0)) break;
                    pos++;
                } else {
                    uint32_t cp = 0;
                    int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
                    if (blen < 0) return -1;
                    if (!dotall && ch_re_is_unicode_line_term(cp)) break;
                    pos += (uint32_t)blen;
                }
                cnt++;
                if (cnt == minr) min_pos = pos;
            }
            if (cnt < minr) goto backtrack;
            if (cnt > minr) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = ch_re_step_back_utf8(s, pos, min_pos);
                e.limit = min_pos;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_DOT_LAZY: {
            int dotall = (ins.a != 0);
            uint32_t minr = ins.b, maxr = ins.c;
            for (uint32_t k = 0; k < minr; k++) {
                if (pos >= ulen) goto backtrack;
                uint8_t b0 = s[pos];
                if (b0 < 0x80u) {
                    if (!dotall && ch_re_is_line_term(b0)) goto backtrack;
                    pos++;
                } else {
                    uint32_t cp = 0;
                    int blen = ch_re_decode_bmp_wtf8(s, len, pos, &cp);
                    if (blen < 0) return -1;
                    if (!dotall && ch_re_is_unicode_line_term(cp)) goto backtrack;
                    pos += (uint32_t)blen;
                }
            }
            if (pos < ulen && maxr > minr) {
                ChReBt e;
                e.kind = BT_REP_LAZY_DOT;
                e.aux8 = (uint8_t)dotall;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos;
                e.limit = (maxr == CH_RE_INF) ? CH_RE_INF : (maxr - minr);
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_LOOP_INIT: {
            uint8_t lid = (uint8_t)ins.a;
            if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
            if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
            vm->loop_cnt[lid] = 0;
            vm->loop_pos[lid] = -1;
            break;
        }

        case OP_LOOP_STEP: {
            uint8_t lid = (uint8_t)(ins.a & 0xFFu);
            uint8_t greedy = (uint8_t)((ins.a >> 8u) & 1u);
            uint32_t exit_pc = ins.a >> 16u;
            uint32_t minr = ins.b;
            uint32_t maxr = ins.c;
            uint32_t cnt = (uint32_t)vm->loop_cnt[lid];
            if (cnt < minr) {
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = -1;
                break;
            }
            if (cnt >= maxr) { pc = exit_pc; break; }
            if (greedy) {
                ChReBt e;
                e.kind = BT_SPLIT;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = exit_pc;
                e.pos = pos;
                e.limit = 0;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = (int32_t)pos;
                break;
            } else {
                ChReBt e;
                e.kind = BT_LOOP_LAZY;
                e.aux8 = lid;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos;
                e.limit = cnt + 1u;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                pc = exit_pc;
                break;
            }
        }

        case OP_LOOP_CHECK: {
            if (--vm->steps_left <= 0) return -1;
            uint8_t lid = (uint8_t)ins.a;
            if (vm->loop_pos[lid] >= 0 && (int32_t)pos == vm->loop_pos[lid]) goto backtrack;
            pc = ins.b;
            break;
        }
        }
        continue;

    backtrack:
        if (--vm->steps_left <= 0) return -1;
        if (vm->bt_len <= bt_floor) return 0;
        ChReBt *top = &vm->bt[vm->bt_len - 1u];
        vm_rollback_undo(vm, top->undo_mark);
        switch ((BtKind)top->kind) {
        case BT_SPLIT:
            pc = top->pc;
            pos = top->pos;
            vm->bt_len--;
            break;
        case BT_REP_GREEDY:
            pc = top->pc;
            pos = top->pos;
            if (top->pos > top->limit) {
                top->pos = ch_re_step_back_utf8(s, top->pos, top->limit);
            } else {
                vm->bt_len--;
            }
            break;
        case BT_REP_LAZY_CLASS: {
            uint32_t p0 = top->pos;
            if (p0 < ulen && top->limit > 0) {
                int blen = 0;
                int hit = ch_re_mask_test_wtf8(&re->masks[top->aux16], s, len, p0, &blen);
                if (hit < 0) return -1;
                if (hit) {
                    pos = p0 + (uint32_t)blen;
                    pc = top->pc;
                    uint32_t rem = (top->limit == CH_RE_INF) ? CH_RE_INF : (top->limit - 1u);
                    if (pos < ulen && rem > 0) { top->pos = pos; top->limit = rem; }
                    else vm->bt_len--;
                    break;
                }
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_REP_LAZY_CHAR: {
            uint32_t p0 = top->pos;
            uint8_t ch = (uint8_t)top->aux16;
            uint8_t b0 = (p0 < top->limit) ? s[p0] : 0xFFu;
            uint8_t sc = (top->aux8 && b0 < 0x80u) ? ch_re_ascii_lower(b0) : b0;
            if (p0 < top->limit && sc == ch) {
                pos = p0 + 1u;
                pc = top->pc;
                if (pos < top->limit) top->pos = pos;
                else vm->bt_len--;
                break;
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_REP_LAZY_DOT: {
            uint32_t p0 = top->pos;
            if (p0 < ulen && top->limit > 0) {
                uint32_t cp = 0;
                int blen = ch_re_decode_bmp_wtf8(s, len, p0, &cp);
                if (blen < 0) return -1;
                if (top->aux8 || !ch_re_is_unicode_line_term(cp)) {
                    pos = p0 + (uint32_t)blen;
                    pc = top->pc;
                    uint32_t rem = (top->limit == CH_RE_INF) ? CH_RE_INF : (top->limit - 1u);
                    if (pos < ulen && rem > 0) { top->pos = pos; top->limit = rem; }
                    else vm->bt_len--;
                    break;
                }
            }
            vm->bt_len--;
            goto backtrack;
        }
        case BT_LOOP_LAZY: {
            uint8_t lid = top->aux8;
            pc = top->pc;
            pos = top->pos;
            uint32_t next_cnt = top->limit;
            vm->bt_len--;
            if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
            if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
            vm->loop_cnt[lid] = (int32_t)next_cnt;
            vm->loop_pos[lid] = (int32_t)pos;
            break;
        }
        }
    }
}

static int32_t ch_re_exec_utf8(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len,
    int32_t max_steps
) {
    if (!re || !re->utf8_safe) return -1;
    if (start_pos > input_len) return 0;
    if (input_len > (size_t)INT32_MAX) return -1;

    /* An ASCII literal, and a class without non-ASCII characters, match the same bytes in WTF-8. */
    if (re->fast_kind == CH_RE_FAST_NEVER) return 0;
    if (re->fast_kind == CH_RE_FAST_LITERAL || re->fast_kind == CH_RE_FAST_LITERAL_ICASE ||
        (re->fast_kind == CH_RE_FAST_CLASS_PLUS && re->masks[re->fast_class_idx].non_ascii_mode == 0u)) {
        int32_t ms = 0, me = 0;
        int32_t r = ch_re_exec_fast_tier0(re, input, input_len, start_pos, sticky, &ms, &me);
        if (r == 1 && out_caps && out_caps_len >= 2) {
            out_caps[0] = ms;
            out_caps[1] = me;
        }
        return r;
    }
    if (re->linear && re->linear->ascii_only) {
        return ch_re_exec_linear(re, input, input_len, start_pos, sticky, out_caps, out_caps_len);
    }

    size_t dfa_start = 0;
    int has_dfa_start = 0;
    if (re->dfa && re->dfa->ascii_only) {
        if (re->dfa->exact_end && re->num_captures == 1) {
            int32_t ms = 0, me = 0;
            const int32_t r = dfa_search(re->dfa, input, input_len, start_pos, sticky, &ms, &me);
            if (r == 1 && out_caps && out_caps_len >= 2) {
                out_caps[0] = ms;
                out_caps[1] = me;
            }
            return r;
        }
        if (!sticky) {
            int32_t ms = 0;
            if (dfa_search(re->dfa, input, input_len, start_pos, 0, &ms, NULL) == 0) return 0;
            dfa_start = (size_t)ms;
            has_dfa_start = 1;
        }
    } else if (re->bit_nfa && re->bit_nfa->ascii_only) {
        if (re->bit_nfa->exact_end && re->num_captures == 1) {
            int32_t ms = 0, me = 0;
            const int32_t r = bit_nfa_search(re->bit_nfa, input, input_len, start_pos, sticky, &ms, &me);
            if (r == 1 && out_caps && out_caps_len >= 2) {
                out_caps[0] = ms;
                out_caps[1] = me;
            }
            return r;
        }
        if (!sticky) {
            int32_t ms = 0;
            if (bit_nfa_search(re->bit_nfa, input, input_len, start_pos, 0, &ms, NULL) == 0) return 0;
            dfa_start = (size_t)ms;
            has_dfa_start = 1;
        }
    }

    /* Quick required-literal pre-check on raw UTF-8 bytes */
    if (re->req_lit_len >= 2 && !re->req_is_prefix && !sticky) {
        if (!ch_re_find_lit(input + start_pos, input_len - start_pos, re->req_lit, re->req_lit_len, re->req_lit_icase)) {
            return 0;
        }
    }

    ChReVm vm;
    if (!vm_init(&vm, re->num_captures, max_steps)) return -1;
    int32_t result = 0;

    if (has_dfa_start) {
        vm_reset_caps(vm.caps, re->num_captures);
        result = vm_run_utf8(re, &vm, input, input_len, 0, (uint32_t)dfa_start, 0);
    } else if (re->anchored_start) {
        if (start_pos == 0) {
            result = vm_run_utf8(re, &vm, input, input_len, 0, 0, 0);
        }
    } else if (sticky) {
        result = vm_run_utf8(re, &vm, input, input_len, 0, (uint32_t)start_pos, 0);
    } else {
        size_t pos = start_pos;
        while (pos <= input_len) {
            if (re->anchored_line_start && re->req_is_prefix && re->req_lit_len >= 2) {
                while (pos + re->req_lit_len <= input_len) {
                    const uint8_t *hit = ch_re_find_lit(input + pos, input_len - pos, re->req_lit, re->req_lit_len, re->req_lit_icase);
                    if (!hit) { pos = input_len + 1; break; }
                    size_t cand = (size_t)(hit - input);
                    if (cand == 0) { pos = 0; break; }
                    uint32_t prev_cp = 0;
                    int pbl = ch_re_prev_bmp_wtf8(input, cand, &prev_cp);
                    if (pbl < 0) { vm_destroy(&vm); return -1; }
                    if (ch_re_is_unicode_line_term(prev_cp)) { pos = cand; break; }
                    pos = cand + 1;
                }
                if (pos + re->req_lit_len > input_len) break;
            } else if (!re->anchored_line_start && re->req_is_prefix && re->req_lit_len >= 2) {
                if (pos + re->req_lit_len > input_len) break;
                const uint8_t *hit = ch_re_find_lit(input + pos, input_len - pos, re->req_lit, re->req_lit_len, re->req_lit_icase);
                if (!hit) break;
                pos = (size_t)(hit - input);
            } else if (!re->anchored_line_start && re->first_single_byte >= 0) {
                if (pos >= input_len) break;
                const uint8_t *hit = (const uint8_t *)memchr(input + pos, re->first_single_byte, input_len - pos);
                if (!hit) break;
                pos = (size_t)(hit - input);
            }

            vm.bt_len = 0;
            vm.undo_len = 0;
            vm_reset_caps(vm.caps, re->num_captures);
            int32_t r = vm_run_utf8(re, &vm, input, input_len, 0, (uint32_t)pos, 0);
            if (r != 0) {
                result = r;
                break;
            }
            if (pos >= input_len) break;
            if (input[pos] < 0x80u) {
                pos++;
            } else {
                uint32_t cp = 0;
                int blen = ch_re_decode_bmp_wtf8(input, input_len, pos, &cp);
                if (blen < 0) { result = -1; break; }
                pos += (size_t)blen;
            }
        }
    }

    if (result == 1 && out_caps) {
        int32_t copy_n = re->num_captures * 2;
        if (copy_n > out_caps_len) copy_n = out_caps_len;
        memcpy(out_caps, vm.caps, (size_t)copy_n * sizeof(int32_t));
    }
    vm_destroy(&vm);
    return result;
}

int32_t ch_re_replace_utf8(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t global,
    int32_t sticky,
    const uint8_t *replacement,
    size_t replacement_len,
    uint8_t *inline_buf,
    size_t inline_cap,
    uint8_t **out_buf,
    size_t *out_len,
    int32_t *out_heap,
    int32_t *out_matched,
    int32_t *out_last_index,
    int32_t max_steps
) {
    *out_buf = NULL;
    *out_len = 0;
    *out_heap = 0;
    *out_matched = 0;
    if (out_last_index) *out_last_index = 0;

    if (!re || !re->utf8_safe) return -1;
    if (sticky && start_pos > 0) return -1; /* sticky non-zero lastIndex is UTF-16 offset -> ICU */
    if (start_pos > input_len) return 0;

    int has_dollar = (replacement_len > 0 && memchr(replacement, '$', replacement_len) != NULL);
    if (has_dollar && re->num_captures > CH_RE_MAX_CAPTURES) return -1;

    /* Tier-0 / Tier-1 direct ASCII /g replace loops when replacement has no '$' substitutions. */
    if (!has_dollar && global && !sticky) {
        if (re->fast_kind == CH_RE_FAST_TRIM && replacement_len == 0u) {
            size_t lead = 0u, tail = 0u;
            if (!ch_re_trim_wtf8(&re->masks[re->fast_class_idx], input, input_len, &lead, &tail)) return -1;
            if (re->fast_class_min >= 1u && lead == 0u && tail == input_len) {
                return 0;
            }
            size_t nlen = tail - lead;
            ChReBuf trim_out = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            if (nlen > 0u && !buf_append(&trim_out, input + lead, nlen)) {
                if (trim_out.is_heap) free(trim_out.buf);
                return -1;
            }
            *out_buf = trim_out.buf;
            *out_len = trim_out.len;
            *out_heap = trim_out.is_heap;
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_NONE && !re->anchored_start &&
            re->req_lit_len >= 2u && input_len >= 24u &&
            !(re->dfa && re->dfa->anchored_start) &&
            !(re->bit_nfa && re->bit_nfa->anchored_start)) {
            if (!ch_re_find_lit(input, input_len, re->req_lit, re->req_lit_len, re->req_lit_icase)) {
                return 0;
            }
        }
        if ((re->fast_kind == CH_RE_FAST_LITERAL || re->fast_kind == CH_RE_FAST_LITERAL_ICASE) &&
            !re->fast_bol && !re->fast_eol && !re->fast_wb_start && !re->fast_wb_end) {
            const int ic = (re->fast_kind == CH_RE_FAST_LITERAL_ICASE);
            const uint8_t *lit = re->lit_pool + re->fast_lit_off;
            const size_t llen = re->fast_lit_len;
            const uint8_t *hit = (llen <= input_len) ? ch_re_find_lit(input, input_len, lit, llen, ic) : NULL;
            if (!hit) return 0;
            ChReBuf lout = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            size_t next_copy = 0u;
            while (hit != NULL) {
                size_t m0 = (size_t)(hit - input);
                if (m0 > next_copy && !buf_append(&lout, input + next_copy, m0 - next_copy)) {
                    if (lout.is_heap) free(lout.buf);
                    return -1;
                }
                if (replacement_len > 0u && !buf_append(&lout, replacement, replacement_len)) {
                    if (lout.is_heap) free(lout.buf);
                    return -1;
                }
                next_copy = m0 + llen;
                if (next_copy + llen > input_len) break;
                hit = ch_re_find_lit(input + next_copy, input_len - next_copy, lit, llen, ic);
            }
            if (next_copy < input_len && !buf_append(&lout, input + next_copy, input_len - next_copy)) {
                if (lout.is_heap) free(lout.buf);
                return -1;
            }
            *out_buf = lout.buf;
            *out_len = lout.len;
            *out_heap = lout.is_heap;
            *out_matched = 1;
            return 0;
        }
        if (re->fast_kind == CH_RE_FAST_NONE &&
            ((re->dfa && re->dfa->exact_end && re->dfa->ascii_only) ||
             (re->bit_nfa && re->bit_nfa->exact_end && re->bit_nfa->ascii_only))) {
            const ChRegexDfa *dfa = re->dfa;
            const ChRegexBitNfa *bp = re->bit_nfa;
            int32_t m0 = 0, m1 = 0;
            int32_t r = dfa
                ? dfa_search(dfa, input, input_len, 0u, 0, &m0, &m1)
                : bit_nfa_search(bp, input, input_len, 0u, 0, &m0, &m1);
            if (r < 0) return -1;
            if (r == 0) return 0;
            ChReBuf dout = { inline_buf, 0, inline_buf ? inline_cap : 0, 0 };
            size_t next_copy = 0u;
            for (;;) {
                size_t s0 = (size_t)m0, s1 = (size_t)m1;
                if (s0 >= next_copy) {
                    if (s0 > next_copy && !buf_append(&dout, input + next_copy, s0 - next_copy)) {
                        if (dout.is_heap) free(dout.buf);
                        return -1;
                    }
                    if (replacement_len > 0u && !buf_append(&dout, replacement, replacement_len)) {
                        if (dout.is_heap) free(dout.buf);
                        return -1;
                    }
                    next_copy = s1;
                }
                size_t next_pos = (s1 == s0) ? (s0 + 1u) : s1;
                if (next_pos > input_len) break;
                if (s1 == s0 && input[s0] >= 0x80u) {
                    uint32_t cp = 0;
                    const int size = ch_re_decode_bmp_wtf8(input, input_len, s0, &cp);
                    if (size < 0) {
                        if (dout.is_heap) free(dout.buf);
                        return -1;
                    }
                    next_pos = s0 + (size_t)size;
                }
                r = dfa
                    ? dfa_search(dfa, input, input_len, next_pos, 0, &m0, &m1)
                    : bit_nfa_search(bp, input, input_len, next_pos, 0, &m0, &m1);
                if (r < 0) {
                    if (dout.is_heap) free(dout.buf);
                    return -1;
                }
                if (r == 0) break;
            }
            if (next_copy < input_len && !buf_append(&dout, input + next_copy, input_len - next_copy)) {
                if (dout.is_heap) free(dout.buf);
                return -1;
            }
            *out_buf = dout.buf;
            *out_len = dout.len;
            *out_heap = dout.is_heap;
            *out_matched = 1;
            return 0;
        }
    }

    int32_t caps[CH_RE_MAX_CAPTURES * 2];
    int32_t caps_needed = has_dollar ? (re->num_captures * 2) : 2;

    ChReBuf out;
    out.buf = inline_buf;
    out.len = 0;
    out.cap = inline_buf ? inline_cap : 0;
    out.is_heap = 0;

    size_t search_pos = global ? 0 : start_pos;
    size_t next_copy = 0;
    int matched_any = 0;

    for (;;) {
        int32_t r = ch_re_exec_utf8(re, input, input_len, search_pos, sticky, caps, caps_needed, max_steps);
        if (r < 0) {
            if (out.is_heap) free(out.buf);
            return -1;
        }
        if (r == 0) break;

        matched_any = 1;
        size_t m0 = (size_t)caps[0];
        size_t m1 = (size_t)caps[1];

        if (m0 >= next_copy) {
            if (m0 > next_copy && !buf_append(&out, input + next_copy, m0 - next_copy)) {
                if (out.is_heap) free(out.buf);
                return -1;
            }
            if (has_dollar) {
                if (!buf_append_subst(&out, input, input_len, caps, re->num_captures, replacement, replacement_len)) {
                    if (out.is_heap) free(out.buf);
                    return -1;
                }
            } else if (replacement_len > 0) {
                if (!buf_append(&out, replacement, replacement_len)) {
                    if (out.is_heap) free(out.buf);
                    return -1;
                }
            }
            next_copy = m1;
        }

        if (!global) {
            if (sticky && out_last_index) {
                /* Convert byte offset m1 to UTF-16 code unit count for sticky lastIndex */
                int32_t u16 = 0;
                size_t p = 0;
                while (p < m1) {
                    if (input[p] < 0x80u) { p++; u16++; }
                    else {
                        uint32_t cp = 0;
                        int bl = ch_re_decode_bmp_wtf8(input, input_len, p, &cp);
                        if (bl < 0) { if (out.is_heap) free(out.buf); return -1; }
                        p += (size_t)bl;
                        u16++;
                    }
                }
                *out_last_index = u16;
            }
            break;
        }
        if (m1 == m0) {
            if (m0 >= input_len) break;
            if (input[m0] < 0x80u) {
                search_pos = m0 + 1;
            } else {
                uint32_t cp = 0;
                int bl = ch_re_decode_bmp_wtf8(input, input_len, m0, &cp);
                if (bl < 0) { if (out.is_heap) free(out.buf); return -1; }
                search_pos = m0 + (size_t)bl;
            }
        } else {
            search_pos = m1;
        }
    }

    if (!matched_any) {
        if (out.is_heap) free(out.buf);
        return 0;
    }

    if (next_copy < input_len) {
        if (!buf_append(&out, input + next_copy, input_len - next_copy)) {
            if (out.is_heap) free(out.buf);
            return -1;
        }
    }

    *out_buf = out.buf;
    *out_len = out.len;
    *out_heap = out.is_heap;
    *out_matched = 1;
    return 0;
}

/* ============================================================================
 * Non-Unicode UTF-16 Code-Unit VM (ECMA-262 16-bit code unit semantics)
 * ============================================================================ */

static inline int ch_re_mask_test_u16(const ReMask *rm, uint16_t u) {
    if (u < 0x80u) return mask_test(rm->m, (uint8_t)u);
    return ch_re_mask_test_non_ascii(rm, (uint32_t)u);
}

static int32_t vm_run_utf16(
    const ChRegex *re,
    ChReVm *vm,
    const uint16_t *s,
    size_t len,
    uint32_t start_pc,
    uint32_t start_pos,
    uint32_t bt_floor,
    int dir
) {
    const ChReInsn *code = re->code;
    uint32_t pc = start_pc;
    uint32_t pos = start_pos;
    uint32_t ulen = (uint32_t)len;

    for (;;) {
        if (--vm->steps_left <= 0) return -1;
        ChReInsn ins = code[pc++];

        switch (ins.op) {
        case OP_MATCH:
            vm->caps[1] = (int32_t)pos;
            return 1;

        case OP_LOOK_MATCH:
            return 1;

        case OP_FAIL:
            goto backtrack;

        case OP_CHAR:
            if (dir > 0) {
                if (pos >= ulen || s[pos] != (uint16_t)ins.a) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || s[pos - 1u] != (uint16_t)ins.a) goto backtrack;
                pos--;
            }
            break;

        case OP_CHAR_ICASE:
            if (dir > 0) {
                if (pos >= ulen || s[pos] >= 0x80u || ch_re_ascii_lower((uint8_t)s[pos]) != (uint8_t)ins.a) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || s[pos - 1u] >= 0x80u || ch_re_ascii_lower((uint8_t)s[pos - 1u]) != (uint8_t)ins.a) goto backtrack;
                pos--;
            }
            break;

        case OP_LIT: {
            if (pos + ins.b > ulen) goto backtrack;
            const uint8_t *lit = re->lit_pool + ins.a;
            for (uint32_t i = 0; i < ins.b; i++) {
                if (s[pos + i] != (uint16_t)lit[i]) goto backtrack;
            }
            pos += ins.b;
            break;
        }

        case OP_LIT_ICASE: {
            if (pos + ins.b > ulen) goto backtrack;
            const uint8_t *lit = re->lit_pool + ins.a;
            for (uint32_t i = 0; i < ins.b; i++) {
                uint16_t cu = s[pos + i];
                if (cu >= 0x80u || ch_re_ascii_lower((uint8_t)cu) != lit[i]) goto backtrack;
            }
            pos += ins.b;
            break;
        }

        case OP_DOT:
            if (dir > 0) {
                if (pos >= ulen || ch_re_is_unicode_line_term((uint32_t)s[pos])) goto backtrack;
                pos++;
            } else {
                if (pos == 0 || ch_re_is_unicode_line_term((uint32_t)s[pos - 1u])) goto backtrack;
                pos--;
            }
            break;

        case OP_ANY:
            if (dir > 0) {
                if (pos >= ulen) goto backtrack;
                pos++;
            } else {
                if (pos == 0) goto backtrack;
                pos--;
            }
            break;

        case OP_CLASS: {
            if (dir > 0) {
                if (pos >= ulen) goto backtrack;
                int hit = ch_re_mask_test_u16(&re->masks[ins.a], s[pos]);
                if (hit < 0) return -1;
                if (!hit) goto backtrack;
                pos++;
            } else {
                if (pos == 0) goto backtrack;
                int hit = ch_re_mask_test_u16(&re->masks[ins.a], s[pos - 1u]);
                if (hit < 0) return -1;
                if (!hit) goto backtrack;
                pos--;
            }
            break;
        }

        case OP_BOL:
            if (pos != 0) {
                if (!ins.a || !ch_re_is_unicode_line_term((uint32_t)s[pos - 1u])) goto backtrack;
            }
            break;

        case OP_EOL:
            if (pos != ulen) {
                if (!ins.a || !ch_re_is_unicode_line_term((uint32_t)s[pos])) goto backtrack;
            }
            break;

        case OP_WB: {
            int l = (pos > 0 && s[pos - 1u] < 0x80u) ? ch_re_is_word((uint8_t)s[pos - 1u]) : 0;
            int r = (pos < ulen && s[pos] < 0x80u) ? ch_re_is_word((uint8_t)s[pos]) : 0;
            if (l == r) goto backtrack;
            break;
        }

        case OP_NWB: {
            int l = (pos > 0 && s[pos - 1u] < 0x80u) ? ch_re_is_word((uint8_t)s[pos - 1u]) : 0;
            int r = (pos < ulen && s[pos] < 0x80u) ? ch_re_is_word((uint8_t)s[pos]) : 0;
            if (l != r) goto backtrack;
            break;
        }

        case OP_JUMP:
            pc = ins.a;
            break;

        case OP_SPLIT: {
            ChReBt e;
            e.kind = BT_SPLIT;
            e.aux8 = 0;
            e.aux16 = 0;
            e.pc = ins.b;
            e.pos = pos;
            e.limit = 0;
            e.undo_mark = vm->undo_len;
            if (!vm_push_bt(vm, e)) return -1;
            pc = ins.a;
            break;
        }

        case OP_SAVE: {
            uint16_t slot = (uint16_t)ins.a;
            int32_t oldv = vm->caps[slot];
            if (oldv != (int32_t)pos) {
                if (!vm_push_undo(vm, UNDO_CAP, slot, oldv)) return -1;
                vm->caps[slot] = (int32_t)pos;
            }
            break;
        }

        case OP_CLEAR_CAPS: {
            for (uint32_t g = ins.a; g <= ins.b; g++) {
                uint16_t s0 = (uint16_t)(g * 2u);
                uint16_t s1 = (uint16_t)(g * 2u + 1u);
                if (vm->caps[s0] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s0, vm->caps[s0])) return -1;
                    vm->caps[s0] = -1;
                }
                if (vm->caps[s1] != -1) {
                    if (!vm_push_undo(vm, UNDO_CAP, s1, vm->caps[s1])) return -1;
                    vm->caps[s1] = -1;
                }
            }
            break;
        }

        case OP_BACKREF: {
            int32_t cs = -1, ce = -1;
            if (ins.c == 0) {
                uint32_t g = ins.a;
                if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                    cs = vm->caps[g * 2u];
                    ce = vm->caps[g * 2u + 1u];
                }
            } else {
                uint32_t mask = ins.a;
                while (mask) {
                    uint32_t g = (uint32_t)__builtin_ctz(mask);
                    mask &= mask - 1u;
                    if (vm->caps[g * 2u] >= 0 && vm->caps[g * 2u + 1u] >= 0) {
                        cs = vm->caps[g * 2u];
                        ce = vm->caps[g * 2u + 1u];
                        break;
                    }
                }
            }
            if (cs < 0 || ce < 0) break;
            uint32_t clen = (uint32_t)(ce - cs);
            uint32_t cmp_pos;
            if (dir > 0) {
                if (pos + clen > ulen) goto backtrack;
                cmp_pos = pos;
            } else {
                if (pos < clen) goto backtrack;
                cmp_pos = pos - clen;
            }
            if (ins.b) {
                for (uint32_t i = 0; i < clen; i++) {
                    uint16_t a = s[cmp_pos + i], b = s[(uint32_t)cs + i];
                    if (a >= 0x80u || b >= 0x80u) {
                        if (re_canonicalize(a) != re_canonicalize(b)) goto backtrack;
                        continue;
                    }
                    if (ch_re_ascii_lower((uint8_t)a) != ch_re_ascii_lower((uint8_t)b)) goto backtrack;
                }
            } else {
                for (uint32_t i = 0; i < clen; i++) {
                    if (s[cmp_pos + i] != s[(uint32_t)cs + i]) goto backtrack;
                }
            }
            pos = (dir > 0) ? (pos + clen) : (pos - clen);
            break;
        }

        case OP_LOOKAHEAD:
        case OP_LOOKBEHIND: {
            if (vm->look_depth >= CH_RE_MAX_LOOKAHEAD_DEPTH) return -1;
            uint32_t save_bt = vm->bt_len;
            uint32_t save_undo = vm->undo_len;
            int sub_dir = (ins.op == OP_LOOKBEHIND) ? -1 : 1;
            vm->look_depth++;
            int32_t r = vm_run_utf16(re, vm, s, len, ins.a, pos, save_bt, sub_dir);
            vm->look_depth--;
            vm->bt_len = save_bt;
            if (r < 0) return -1;
            if (ins.b) {
                if (!r) {
                    vm_rollback_undo(vm, save_undo);
                    goto backtrack;
                }
            } else {
                vm_rollback_undo(vm, save_undo);
                if (r) goto backtrack;
            }
            break;
        }

        case OP_REP_CLASS_GREEDY: {
            const ReMask *rm = &re->masks[ins.a];
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            uint32_t limit = maxr < avail ? maxr : avail;
            uint32_t cnt = 0;
            while (cnt < limit) {
                int hit = ch_re_mask_test_u16(rm, s[pos]);
                if (hit < 0) return -1;
                if (!hit) break;
                pos++; cnt++;
            }
            if (cnt < minr) goto backtrack;
            uint32_t min_p = start_p + minr;
            if (pos > min_p) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = min_p;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CLASS_LAZY: {
            const ReMask *rm = &re->masks[ins.a];
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            if (avail < minr) goto backtrack;
            for (uint32_t i = 0; i < minr; i++) {
                int hit = ch_re_mask_test_u16(rm, s[pos]);
                if (hit < 0) return -1;
                if (!hit) goto backtrack;
                pos++;
            }
            uint32_t max_p = (maxr == CH_RE_INF || maxr > avail) ? ulen : (start_p + maxr);
            if (pos < max_p) {
                int hit = ch_re_mask_test_u16(rm, s[pos]);
                if (hit < 0) return -1;
                if (hit) {
                    ChReBt e;
                    e.kind = BT_REP_LAZY_CLASS;
                    e.aux8 = 0;
                    e.aux16 = (uint16_t)ins.a;
                    e.pc = pc;
                    e.pos = pos + 1u;
                    e.limit = max_p;
                    e.undo_mark = vm->undo_len;
                    if (!vm_push_bt(vm, e)) return -1;
                }
            }
            break;
        }

        case OP_REP_CHAR_GREEDY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            uint8_t ic = (uint8_t)((ins.a >> 8u) & 1u);
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            uint32_t limit = maxr < avail ? maxr : avail;
            uint32_t cnt = 0;
            if (ic) {
                while (cnt < limit && s[pos] < 0x80u && ch_re_ascii_lower((uint8_t)s[pos]) == ch) { pos++; cnt++; }
            } else {
                while (cnt < limit && s[pos] == (uint16_t)ch) { pos++; cnt++; }
            }
            if (cnt < minr) goto backtrack;
            uint32_t min_p = start_p + minr;
            if (pos > min_p) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = min_p;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_CHAR_LAZY: {
            uint8_t ch = (uint8_t)(ins.a & 0xFFu);
            uint8_t ic = (uint8_t)((ins.a >> 8u) & 1u);
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            if (avail < minr) goto backtrack;
            if (ic) {
                for (uint32_t i = 0; i < minr; i++) {
                    if (s[pos] >= 0x80u || ch_re_ascii_lower((uint8_t)s[pos]) != ch) goto backtrack;
                    pos++;
                }
            } else {
                for (uint32_t i = 0; i < minr; i++) {
                    if (s[pos] != (uint16_t)ch) goto backtrack;
                    pos++;
                }
            }
            uint32_t max_p = (maxr == CH_RE_INF || maxr > avail) ? ulen : (start_p + maxr);
            if (pos < max_p) {
                int match_next = ic ? (s[pos] < 0x80u && ch_re_ascii_lower((uint8_t)s[pos]) == ch) : (s[pos] == (uint16_t)ch);
                if (match_next) {
                    ChReBt e;
                    e.kind = BT_REP_LAZY_CHAR;
                    e.aux8 = ic;
                    e.aux16 = ch;
                    e.pc = pc;
                    e.pos = pos + 1u;
                    e.limit = max_p;
                    e.undo_mark = vm->undo_len;
                    if (!vm_push_bt(vm, e)) return -1;
                }
            }
            break;
        }

        case OP_REP_DOT_GREEDY: {
            int da = (int)ins.a;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            uint32_t limit = maxr < avail ? maxr : avail;
            uint32_t cnt = 0;
            if (da) {
                cnt = limit;
                pos += limit;
            } else {
                while (cnt < limit && !ch_re_is_unicode_line_term((uint32_t)s[pos])) { pos++; cnt++; }
            }
            if (cnt < minr) goto backtrack;
            uint32_t min_p = start_p + minr;
            if (pos > min_p) {
                ChReBt e;
                e.kind = BT_REP_GREEDY;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos - 1u;
                e.limit = min_p;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_REP_DOT_LAZY: {
            int da = (int)ins.a;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t start_p = pos;
            uint32_t avail = ulen - pos;
            if (avail < minr) goto backtrack;
            if (da) {
                pos += minr;
            } else {
                for (uint32_t i = 0; i < minr; i++) {
                    if (ch_re_is_unicode_line_term((uint32_t)s[pos])) goto backtrack;
                    pos++;
                }
            }
            uint32_t max_p = (maxr == CH_RE_INF || maxr > avail) ? ulen : (start_p + maxr);
            if (pos < max_p && (da || !ch_re_is_unicode_line_term((uint32_t)s[pos]))) {
                ChReBt e;
                e.kind = BT_REP_LAZY_DOT;
                e.aux8 = (uint8_t)da;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos + 1u;
                e.limit = max_p;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
            }
            break;
        }

        case OP_LOOP_INIT: {
            uint8_t lid = (uint8_t)ins.a;
            if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
            if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
            vm->loop_cnt[lid] = 0;
            vm->loop_pos[lid] = -1;
            break;
        }

        case OP_LOOP_STEP: {
            uint8_t lid = (uint8_t)(ins.a & 0xFFu);
            int greedy = (int)((ins.a >> 8u) & 1u);
            uint32_t exit_pc = ins.a >> 16u;
            uint32_t minr = ins.b, maxr = ins.c;
            uint32_t cnt = (uint32_t)vm->loop_cnt[lid];
            if (cnt >= maxr) {
                pc = exit_pc;
                break;
            }
            if (cnt < minr) {
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = (int32_t)pos;
                break;
            }
            if (greedy) {
                ChReBt e;
                e.kind = BT_SPLIT;
                e.aux8 = 0;
                e.aux16 = 0;
                e.pc = exit_pc;
                e.pos = pos;
                e.limit = 0;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, (int32_t)cnt)) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)(cnt + 1u);
                vm->loop_pos[lid] = (int32_t)pos;
                break;
            } else {
                ChReBt e;
                e.kind = BT_LOOP_LAZY;
                e.aux8 = lid;
                e.aux16 = 0;
                e.pc = pc;
                e.pos = pos;
                e.limit = cnt + 1u;
                e.undo_mark = vm->undo_len;
                if (!vm_push_bt(vm, e)) return -1;
                pc = exit_pc;
                break;
            }
        }

        case OP_LOOP_CHECK: {
            uint8_t lid = (uint8_t)ins.a;
            if ((int32_t)pos == vm->loop_pos[lid]) {
                uint32_t head_pc = ins.b;
                uint32_t minr = code[head_pc].b;
                if ((uint32_t)vm->loop_cnt[lid] > minr) {
                    goto backtrack;
                }
            }
            pc = ins.b;
            break;
        }

        default:
            return -1;
        }
        continue;

    backtrack:
        while (vm->bt_len > bt_floor) {
            ChReBt e = vm->bt[--vm->bt_len];
            vm_rollback_undo(vm, e.undo_mark);
            switch (e.kind) {
            case BT_SPLIT:
                pc = e.pc;
                pos = e.pos;
                goto resume_u16;
            case BT_REP_GREEDY: {
                uint32_t cur = e.pos;
                if (cur > e.limit) {
                    ChReBt next_e = e;
                    next_e.pos = cur - 1u;
                    if (!vm_push_bt(vm, next_e)) return -1;
                }
                pc = e.pc;
                pos = cur;
                goto resume_u16;
            }
            case BT_REP_LAZY_CLASS: {
                uint32_t cur = e.pos;
                if (cur < e.limit) {
                    int hit = ch_re_mask_test_u16(&re->masks[e.aux16], s[cur]);
                    if (hit < 0) return -1;
                    if (hit) {
                        ChReBt next_e = e;
                        next_e.pos = cur + 1u;
                        if (!vm_push_bt(vm, next_e)) return -1;
                    }
                }
                pc = e.pc;
                pos = cur;
                goto resume_u16;
            }
            case BT_REP_LAZY_CHAR: {
                uint32_t cur = e.pos;
                if (cur < e.limit) {
                    int hit = e.aux8 ? (s[cur] < 0x80u && ch_re_ascii_lower((uint8_t)s[cur]) == (uint8_t)e.aux16)
                                     : (s[cur] == e.aux16);
                    if (hit) {
                        ChReBt next_e = e;
                        next_e.pos = cur + 1u;
                        if (!vm_push_bt(vm, next_e)) return -1;
                    }
                }
                pc = e.pc;
                pos = cur;
                goto resume_u16;
            }
            case BT_REP_LAZY_DOT: {
                uint32_t cur = e.pos;
                if (cur < e.limit && (e.aux8 || !ch_re_is_unicode_line_term((uint32_t)s[cur]))) {
                    ChReBt next_e = e;
                    next_e.pos = cur + 1u;
                    if (!vm_push_bt(vm, next_e)) return -1;
                }
                pc = e.pc;
                pos = cur;
                goto resume_u16;
            }
            case BT_LOOP_LAZY: {
                uint8_t lid = e.aux8;
                if (!vm_push_undo(vm, UNDO_LOOP_CNT, lid, vm->loop_cnt[lid])) return -1;
                if (!vm_push_undo(vm, UNDO_LOOP_POS, lid, vm->loop_pos[lid])) return -1;
                vm->loop_cnt[lid] = (int32_t)e.limit;
                vm->loop_pos[lid] = (int32_t)e.pos;
                pc = e.pc;
                pos = e.pos;
                goto resume_u16;
            }
            default:
                return -1;
            }
        }
        return 0;
    resume_u16:
        continue;
    }
}

int32_t ch_re_exec_utf16(
    const ChRegex *re,
    const uint16_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len,
    int32_t max_steps
) {
    if (!re || !re->utf16_safe) return -1;
    if (start_pos > input_len) return 0;
    if (input_len > 0x7FFFFFFFu) return -1;
    if (re->wide) re = re->wide;
    /* A match starts with a character of this class. */
    const ReMask *first = NULL;
    for (uint32_t pc = 0u; pc < re->code_len; pc++) {
        const ChReInsn ins = re->code[pc];
        if (ins.op == OP_SAVE) continue;
        if (ins.op == OP_CLASS || ((ins.op == OP_REP_CLASS_GREEDY || ins.op == OP_REP_CLASS_LAZY) && ins.b > 0u)) {
            first = &re->masks[ins.a];
            if (first->non_ascii_mode == RE_NA_COMPLEX) first = NULL;
        }
        break;
    }

    ChReVm vm;
    if (!vm_init(&vm, re->num_captures, max_steps)) return -1;

    size_t end_try = (sticky || re->anchored_start) ? start_pos : input_len;
    if (re->anchored_start && start_pos > 0) {
        vm_destroy(&vm);
        return 0;
    }

    int32_t result = 0;
    for (size_t pos = start_pos; pos <= end_try; pos++) {
        if (re->anchored_line_start && pos > 0 && !ch_re_is_unicode_line_term((uint32_t)input[pos - 1u])) {
            continue;
        }
        if (first && (pos >= input_len || !ch_re_mask_test_u16(first, input[pos]))) continue;
        vm.bt_len = 0;
        vm.undo_len = 0;
        for (int32_t i = 0; i < re->num_captures * 2; i++) vm.caps[i] = -1;
        vm.caps[0] = (int32_t)pos;
        int32_t r = vm_run_utf16(re, &vm, input, input_len, 0, (uint32_t)pos, 0, 1);
        if (r < 0) {
            result = -1;
            break;
        }
        if (r == 1) {
            result = 1;
            if (out_caps && out_caps_len > 0) {
                int32_t n = re->num_captures * 2;
                if (n > out_caps_len) n = out_caps_len;
                memcpy(out_caps, vm.caps, (size_t)n * sizeof(int32_t));
            }
            break;
        }
    }
    vm_destroy(&vm);
    return result;
}

int32_t ch_re_has_match(
    const ChRegex *re,
    const uint8_t *input,
    size_t len,
    int32_t encoding,
    size_t start_pos,
    int32_t sticky,
    int32_t max_steps
) {
    if (encoding == CH_RE_SUBJECT_ASCII) {
        return ch_re_test_ascii(re, input, len, start_pos, sticky, NULL, NULL, max_steps);
    }
    if (re && re->utf8_safe && start_pos <= len && len <= (size_t)INT32_MAX) {
        if (re->dfa && re->dfa->ascii_only) {
            return dfa_search(re->dfa, input, len, start_pos, sticky, NULL, NULL);
        }
        if (re->bit_nfa && re->bit_nfa->ascii_only) {
            return bit_nfa_search(re->bit_nfa, input, len, start_pos, sticky, NULL, NULL);
        }
    }
    return ch_re_exec_utf8(re, input, len, start_pos, sticky, NULL, 0, max_steps);
}

int32_t ch_re_find_matches(
    const ChRegex *re,
    const void *input,
    size_t len,
    int32_t encoding,
    size_t start_pos,
    int32_t global,
    int32_t sticky,
    int32_t *inline_buf,
    int32_t inline_cap,
    int32_t **out,
    int32_t max_steps
) {
    *out = inline_buf;
    if (!re) return -1;
    const int32_t stride = re->num_captures * 2;
    int32_t *buf = inline_buf;
    size_t cap = inline_cap > 0 ? (size_t)inline_cap : 0u;
    size_t used = 0u;
    int32_t count = 0;
    size_t pos = global ? 0u : start_pos;
    while (pos <= len) {
        if (cap - used < (size_t)stride) {
            const size_t new_cap = (cap < 128u ? 256u : cap * 2u) + (size_t)stride;
            int32_t *grown = (int32_t *)malloc(new_cap * sizeof(int32_t));
            if (!grown) goto bail;
            if (used > 0u) memcpy(grown, buf, used * sizeof(int32_t));
            if (buf != inline_buf) free(buf);
            buf = grown;
            cap = new_cap;
        }
        int32_t *caps = buf + used;
        for (int32_t i = 0; i < stride; i++) caps[i] = -1;
        int32_t r;
        switch (encoding) {
        case CH_RE_SUBJECT_ASCII:
            r = ch_re_exec_ascii(re, (const uint8_t *)input, len, pos, sticky, caps, stride, max_steps);
            break;
        case CH_RE_SUBJECT_WTF8:
            r = ch_re_exec_utf8(re, (const uint8_t *)input, len, pos, sticky, caps, stride, max_steps);
            break;
        default:
            r = ch_re_exec_utf16(re, (const uint16_t *)input, len, pos, sticky, caps, stride, max_steps);
            break;
        }
        if (r < 0 || count == INT32_MAX) goto bail;
        if (r == 0) break;
        used += (size_t)stride;
        count++;
        if (!global) break;
        const size_t m0 = (size_t)caps[0], m1 = (size_t)caps[1];
        if (m1 != m0) {
            pos = m1;
        } else if (encoding == CH_RE_SUBJECT_WTF8 && m0 < len && ((const uint8_t *)input)[m0] >= 0x80u) {
            uint32_t cp = 0;
            const int size = ch_re_decode_bmp_wtf8((const uint8_t *)input, len, m0, &cp);
            if (size < 0) goto bail;
            pos = m0 + (size_t)size;
        } else {
            pos = m0 + 1u;
        }
    }
    *out = buf;
    return count;
bail:
    if (buf != inline_buf) free(buf);
    return -1;
}
