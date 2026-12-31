// @ref LLP 0001#regexp-tiers -- ICU runs only the patterns that ch_re_compile refuses, and matches that reach its limits
//
// The RegExp engine of ICU on Apple platforms. It comes from the library of the system (`libicucore`, public header
// `unicode/uregex.h`) and not from `NSRegularExpression`, because Foundation loads more than 600 libraries at the start of
// a process (LLP 0006#program-start).
#include "RegExpABI.h"

#if defined(__APPLE__)

#include <unicode/uregex.h>

ChIcuRegex *ch_icu_re_open(const uint16_t *pattern, int32_t length, int32_t ignoreCase, int32_t multiline) {
    UErrorCode status = U_ZERO_ERROR;
    const uint32_t flags = (ignoreCase ? UREGEX_CASE_INSENSITIVE : 0u) | (multiline ? UREGEX_MULTILINE : 0u);
    URegularExpression *re = uregex_open((const UChar *)pattern, length, flags, NULL, &status);
    if (U_FAILURE(status)) {
        if (re != NULL) uregex_close(re);
        return NULL;
    }
    return (ChIcuRegex *)re;
}

void ch_icu_re_close(ChIcuRegex *re) {
    if (re != NULL) uregex_close((URegularExpression *)re);
}

int32_t ch_icu_re_group_count(ChIcuRegex *re) {
    UErrorCode status = U_ZERO_ERROR;
    const int32_t count = uregex_groupCount((URegularExpression *)re, &status);
    return U_FAILURE(status) ? 0 : count;
}

int32_t ch_icu_re_match(ChIcuRegex *handle, const uint16_t *text, int32_t length, int32_t start, int32_t anchored,
                        int32_t *spans, int32_t groups) {
    static const UChar empty[1] = {0};
    URegularExpression *re = (URegularExpression *)handle;
    UErrorCode status = U_ZERO_ERROR;
    uregex_setText(re, text != NULL ? (const UChar *)text : empty, length, &status);
    uregex_setRegion(re, start, length, &status);
    // `^`, `\b`, and lookbehinds see the text before `start`.
    uregex_useAnchoringBounds(re, 0, &status);
    uregex_useTransparentBounds(re, 1, &status);
    const UBool found = anchored ? uregex_lookingAt(re, -1, &status) : uregex_find(re, -1, &status);
    if (U_FAILURE(status) || !found) return 0;
    for (int32_t group = 0; group < groups; group++) {
        spans[2 * group] = uregex_start(re, group, &status);
        spans[2 * group + 1] = uregex_end(re, group, &status);
        if (U_FAILURE(status)) return 0;
    }
    return 1;
}

#endif
