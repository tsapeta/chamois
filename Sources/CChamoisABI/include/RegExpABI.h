#ifndef CHAMOIS_REGEXP_ABI_H
#define CHAMOIS_REGEXP_ABI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ChRegex ChRegex;

/* Matches JSRegExpFlags rawValue */
#define CH_RE_FLAG_HAS_INDICES  (1u << 0)
#define CH_RE_FLAG_GLOBAL       (1u << 1)
#define CH_RE_FLAG_ICASE        (1u << 2)
#define CH_RE_FLAG_MULTILINE    (1u << 3)
#define CH_RE_FLAG_DOTALL       (1u << 4)
#define CH_RE_FLAG_UNICODE      (1u << 5)
#define CH_RE_FLAG_UNICODE_SETS (1u << 6)
#define CH_RE_FLAG_STICKY       (1u << 7)

#define CH_RE_MAX_CAPTURES 32 /* includes group 0 (up to 31 capturing groups) */

/* Compile an ECMAScript regex pattern for fast native ASCII execution.
 * Returns NULL if the pattern uses features handled by the ICU fallback
 * (e.g., lookbehind, named groups, \p{}, v-mode sets, >31 captures, or
 * unicode-mode non-ASCII escapes). Syntax validity is pre-checked by caller. */
ChRegex *ch_re_compile(const uint8_t *pattern, size_t pattern_len, uint8_t flags);
void ch_re_free(ChRegex *re);

/* Number of capture groups INCLUDING group 0 (>= 1). */
int32_t ch_re_capture_count(const ChRegex *re);

/* The number of capture groups (without group 0) of a pattern whose syntax is surely valid, or -1 when
 * the caller must use the full check of the syntax. It accepts only frequent syntax without the flags
 * u and v (LLP 0001#regexp-tiers). */
int32_t ch_re_scan_simple(const uint8_t *pattern, size_t pattern_len, uint8_t flags);

/* Inline fast-match classification for ChRegExpFastEntry (avoids cross-TU calls on common patterns). */
#define CH_RE_INLINE_GENERAL      0u
#define CH_RE_INLINE_ALWAYS_EMPTY 1u
#define CH_RE_INLINE_BOL_LIT      2u
#define CH_RE_INLINE_BYTE_LIT     3u
#define CH_RE_INLINE_TRIM_WS      4u

void ch_re_inline_fast_info(
    const ChRegex *re,
    uint8_t *out_kind,
    uint8_t *out_lit_len,
    uint8_t out_lit[6]
);

/* Non-zero if this compiled regex can execute directly on BMP WTF-8 byte buffers. */
int32_t ch_re_is_utf8_safe(const ChRegex *re);

/* Non-zero if this compiled regex can execute directly on UTF-16 code unit buffers. */
int32_t ch_re_is_utf16_safe(const ChRegex *re);

/* Execute on ASCII byte buffer input[0..input_len) starting at start_pos.
 * sticky: if non-zero, only matches beginning at start_pos.
 * out_caps: int32_t array of length out_caps_len (pairs [start, end], -1 if unset).
 *           May be NULL if only existence is needed.
 * max_steps: step budget (0 = the default limit).
 * Returns: 1 = matched, 0 = no match, -1 = step budget bailout (fall back to ICU). */
int32_t ch_re_exec_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len,
    int32_t max_steps
);

/* Execute non-Unicode regex on UTF-16 code unit buffer input[0..input_len).
 * Requires ch_re_is_utf8_safe(re) != 0; every '.' matches one UTF-16 code unit.
 * Returns: 1 = matched, 0 = no match, -1 = bailout (fall back to ICU). */
int32_t ch_re_exec_utf16(
    const ChRegex *re,
    const uint16_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_caps,
    int32_t out_caps_len,
    int32_t max_steps
);

/* Fast ASCII test (skips full capture materialization when possible).
 * If out_start / out_end are non-NULL and matched, writes match span [start, end).
 * Returns: 1 = matched, 0 = no match, -1 = bailout. */
int32_t ch_re_test_ascii(
    const ChRegex *re,
    const uint8_t *input,
    size_t input_len,
    size_t start_pos,
    int32_t sticky,
    int32_t *out_start,
    int32_t *out_end,
    int32_t max_steps
);

/* Fast ASCII RegExp replace supporting full ECMA-262 GetSubstitution
 * ($$, $&, $`, $', $n, $nn) when pattern has no named capture groups.
 * If result fits in inline_buf[0..inline_cap), writes there with *out_heap = 0;
 * otherwise allocates via malloc() with *out_heap = 1 (caller frees *out_buf).
 * If no match occurred, sets *out_matched = 0 and *out_buf = NULL.
 * Returns: 0 = ok, -1 = bailout/OOM (fall back to ICU). */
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
);

/* Fast ASCII RegExp replace length-only pass for unread AOT results (no '$' substitution).
 * Runs the identical match loop and computes *out_len, *out_matched, and *out_last_index
 * without allocating or copying output string bytes. Returns 0 = ok, -1 = bailout. */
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
);

/* Fast UTF-8/WTF-8 RegExp replace (same contract as ch_re_replace_ascii, requires
 * ch_re_is_utf8_safe(re) != 0; bails with -1 on 4-byte astral sequences). */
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
);

/* The encoding of the subject of ch_re_find_matches. */
#define CH_RE_SUBJECT_ASCII 0
#define CH_RE_SUBJECT_WTF8  1 /* requires ch_re_is_utf8_safe(re) != 0 */
#define CH_RE_SUBJECT_UTF16 2 /* requires ch_re_is_utf16_safe(re) != 0 */

/* Finds the matches of a replace: with `global` all matches from the start of the subject, else the
 * first match at or after start_pos. `len` and all offsets count bytes, or code units for UTF-16.
 * Each match takes 2 * ch_re_capture_count(re) values: the [start, end) pairs of group 0 and of the
 * capture groups (-1 for a group without a match). *out is inline_buf when the matches fit there,
 * else a malloc() block that the caller frees.
 * Returns: the number of matches, or -1 = bailout/OOM (fall back to ICU, *out is then inline_buf). */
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
);

/* 1 when the subject has a match at or after start_pos (with sticky: at start_pos), 0 when it has
 * none, -1 = bailout. `encoding` is CH_RE_SUBJECT_ASCII or CH_RE_SUBJECT_WTF8. */
int32_t ch_re_has_match(
    const ChRegex *re,
    const uint8_t *input,
    size_t len,
    int32_t encoding,
    size_t start_pos,
    int32_t sticky,
    int32_t max_steps
);

#if defined(__APPLE__) || defined(__ANDROID__)
/* The RegExp engine of ICU in the system library (Apple: libicucore in RegExpICU.c; Android: java.util.regex.Pattern in
 * AndroidRegExp.c), for the patterns that ch_re_compile refuses. A handle keeps the state of its last match, so only one
 * thread at a time can use it. */
typedef struct ChIcuRegex ChIcuRegex;
/* NULL when ICU does not accept the pattern. */
ChIcuRegex *ch_icu_re_open(const uint16_t *pattern, int32_t length, int32_t ignoreCase, int32_t multiline);
void ch_icu_re_close(ChIcuRegex *re);
/* The number of capture groups without group 0. */
int32_t ch_icu_re_group_count(ChIcuRegex *re);
/* Looks for the first match in text[start..<length], or only for a match at `start` when `anchored` is set. Writes the start
 * and the end of the first `groups` groups (with group 0) to `spans` (-1 for a group without a match) and returns 1, or
 * returns 0. */
int32_t ch_icu_re_match(ChIcuRegex *re, const uint16_t *text, int32_t length, int32_t start, int32_t anchored,
                        int32_t *spans, int32_t groups);
#endif

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_REGEXP_ABI_H */
