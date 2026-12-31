// @ref LLP 0007#urls -- The URL standard needs the domain names of UTS #46
//
// Domain names from the ICU library of the system on Apple platforms (`libicucore`, public header `unicode/uidna.h`).
#include "ChamoisApple.h"

#if defined(__APPLE__)

#include <dispatch/dispatch.h>
#include <limits.h>
#include <unicode/uidna.h>

static void ch_idna_open(void *context) {
    UErrorCode status = U_ZERO_ERROR;
    UIDNA *idna = uidna_openUTS46(
        UIDNA_CHECK_BIDI | UIDNA_CHECK_CONTEXTJ | UIDNA_NONTRANSITIONAL_TO_ASCII | UIDNA_NONTRANSITIONAL_TO_UNICODE, &status);
    *(UIDNA **)context = U_FAILURE(status) ? NULL : idna;
}

size_t ch_icu_domain_to_ascii(const char *domain, size_t length, char *out, size_t capacity, int32_t *outErrors) {
    static dispatch_once_t once;
    static UIDNA *idna;
    dispatch_once_f(&once, &idna, ch_idna_open);
    *outErrors = -1;
    if (idna == NULL || length > INT32_MAX || capacity > INT32_MAX) return 0;
    UIDNAInfo info = UIDNA_INFO_INITIALIZER;
    UErrorCode status = U_ZERO_ERROR;
    const int32_t size = uidna_nameToASCII_UTF8(idna, domain, (int32_t)length, out, (int32_t)capacity, &info, &status);
    if (U_FAILURE(status) && status != U_BUFFER_OVERFLOW_ERROR) return 0;
    // The standard allows long names, empty labels, and hyphens at all places.
    *outErrors = (int32_t)(info.errors
        & ~(uint32_t)(UIDNA_ERROR_EMPTY_LABEL | UIDNA_ERROR_LABEL_TOO_LONG | UIDNA_ERROR_DOMAIN_NAME_TOO_LONG
            | UIDNA_ERROR_LEADING_HYPHEN | UIDNA_ERROR_TRAILING_HYPHEN | UIDNA_ERROR_HYPHEN_3_4));
    return size < 0 ? 0 : (size_t)size;
}

#endif
