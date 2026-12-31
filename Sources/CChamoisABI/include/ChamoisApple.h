/*
 * Functions of Foundation, Security, and Network for Apple platforms (AppleFrameworks.m, AppleTLS.m, AppleIntl.m,
 * AppleFetch.m). The first use of a function loads its framework. No other code can use these frameworks, because
 * CoreFoundation and the libraries that it needs take about a third of the start time of a program
 * (LLP 0006#program-start).
 */
#ifndef CHAMOIS_APPLE_H
#define CHAMOIS_APPLE_H

#if defined(__APPLE__)

#include <stddef.h>
#include <stdint.h>
#include "ChamoisPlatform.h"
#include "ChamoisTLS.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Frees an object that a function of this file returned. */
void ch_apple_release(void *object);

/* ---- TLS (AppleTLS.m) ---- */

/* An error of Network.framework. */
enum {
    CH_NW_ERROR_NONE = 0,
    CH_NW_ERROR_POSIX = 1, /* `code` is an error number */
    CH_NW_ERROR_DNS = 2,
    CH_NW_ERROR_TLS = 3,   /* `code` is an OSStatus */
    CH_NW_ERROR_OTHER = 4,
};
typedef struct ChNwError {
    int32_t domain;
    int32_t code;
    const char *message; /* valid during the call of the block */
} ChNwError;

enum { CH_NW_STATE_WAITING = 1, CH_NW_STATE_READY = 2, CH_NW_STATE_FAILED = 3, CH_NW_STATE_CANCELLED = 4 };

typedef struct ChBytes {
    const uint8_t *bytes;
    size_t length;
} ChBytes;

typedef struct ChNwTlsOptions {
    const char *host;               /* NULL for a listener on all addresses */
    uint16_t port;
    const char *serverName;         /* NULL: do not send a name */
    const char *const *alpn;        /* ends with NULL */
    void *identity;                 /* from ch_nw_identity_import, or NULL */
    const ChBytes *caCertificates;  /* DER */
    size_t caCertificateCount;
    int32_t requiresPeerCertificate;
    int32_t rejectsUnauthorized;
} ChNwTlsOptions;

/* The identity in a PKCS #12 file, with more certificates (DER) of its chain. Returns NULL and an OSStatus on error. */
void *ch_nw_identity_import(ChBytes pkcs12, const char *password, const ChBytes *certificates, size_t certificateCount, int32_t *outStatus);

/* Connections and listeners. `ch_apple_release` frees them. */
typedef void (^ChNwVerified)(int32_t authorized, const char *error, const char *subject, const char *issuer);
void *ch_nw_connection_create(const ChNwTlsOptions *options, const char *queueLabel, ChNwVerified verified);
void ch_nw_connection_start(void *connection, const char *queueLabel, void (^onState)(int32_t state, ChNwError error));
void ch_nw_connection_receive(void *connection, uint32_t maximum, void (^onBytes)(const uint8_t *bytes, size_t length, int32_t isLast, ChNwError error));
/* `isLast` ends the stream of this side after the bytes. */
void ch_nw_connection_send(void *connection, const uint8_t *bytes, size_t length, int32_t isLast, void (^onSent)(ChNwError error));
void ch_nw_connection_info(void *connection, ChTlsConnInfo *info, ChTcpAddrInfo *local, ChTcpAddrInfo *peer);
void ch_nw_connection_cancel(void *connection);
/* `onConnection` gets a connection that is not started. */
void *ch_nw_listener_create(const ChNwTlsOptions *options);
void ch_nw_listener_start(void *listener, const char *queueLabel, void (^onState)(int32_t state, uint16_t port, ChNwError error),
                          void (^onConnection)(void *connection));
void ch_nw_listener_cancel(void *listener);

/* ---- Text (AppleIntl.m) ---- */

/* UTF-8 text that the caller must free. `bytes` is NULL when there is no text. */
typedef struct ChText {
    char *bytes;
    size_t length;
} ChText;

/* The Unicode normalization forms of a text. */
enum { CH_NORMALIZE_NFC = 0, CH_NORMALIZE_NFD = 1, CH_NORMALIZE_NFKC = 2, CH_NORMALIZE_NFKD = 3 };
ChText ch_apple_normalize(const char *text, size_t length, int32_t form);

/* The ASCII form (Punycode) of a domain name for the URL standard, from the ICU library of the system (Domain.c). Writes at
 * most `capacity` bytes, and returns the length that the result has. `outErrors` is not 0 for a name that is not valid. */
size_t ch_icu_domain_to_ascii(const char *domain, size_t length, char *out, size_t capacity, int32_t *outErrors);

/* ---- Intl (AppleIntl.m) ---- */

typedef void (^ChTextVisitor)(const char *text, size_t length);

ChText ch_intl_current_locale(void);
ChText ch_intl_current_time_zone(void);
enum { CH_INTL_LIST_LOCALES = 0, CH_INTL_LIST_TIME_ZONES = 1, CH_INTL_LIST_CURRENCIES = 2 };
void ch_intl_list(int32_t list, ChTextVisitor visit);

/* The object for a locale. The functions below get it as `locale`. */
void *ch_intl_locale_create(const char *identifier);
enum {
    CH_INTL_NAME_LOCALE = 0,
    CH_INTL_NAME_LANGUAGE = 1,
    CH_INTL_NAME_REGION = 2,
    CH_INTL_NAME_SCRIPT = 3,
    CH_INTL_NAME_CURRENCY = 4,
    CH_INTL_NAME_CALENDAR = 5, /* the identifier of Unicode, for example `gregory` */
};
ChText ch_intl_display_name(void *locale, int32_t kind, const char *code);
ChText ch_intl_change_case(void *locale, const char *text, size_t length, int32_t upper);
/* Sunday is 1. */
void ch_intl_week(void *locale, int32_t *outFirstWeekday, int32_t *outMinimumDays);

typedef struct ChIntlNumberSymbols {
    ChText decimal, grouping, minus, plus, percent, nan, infinity;
} ChIntlNumberSymbols;
ChIntlNumberSymbols ch_intl_number_symbols(void *locale);
/* The text for one unit of a currency, and the symbol of the currency. */
ChText ch_intl_currency_sample(void *locale, const char *code, ChText *outSymbol);

enum { CH_INTL_STYLE_NONE = 0, CH_INTL_STYLE_SHORT = 1, CH_INTL_STYLE_MEDIUM = 2, CH_INTL_STYLE_LONG = 3, CH_INTL_STYLE_FULL = 4 };
/* A formatter for dates. `timeZone` is NULL for an offset in seconds. The formatter uses the two styles when `templateText`
 * is NULL. */
void *ch_intl_date_formatter_create(void *locale, const char *calendar, const char *timeZone, int32_t offsetSeconds,
                                    const char *templateText, int32_t dateStyle, int32_t timeStyle);
/* A formatter with the same locale, calendar, and time zone for one pattern. */
void *ch_intl_date_formatter_for_pattern(void *formatter, const char *pattern);
ChText ch_intl_date_formatter_pattern(void *formatter);
ChText ch_intl_date_format(void *formatter, double secondsSince1970);
ChText ch_intl_date_pattern_from_template(void *locale, const char *templateText);

enum { CH_INTL_UNITS_FULL = 0, CH_INTL_UNITS_SHORT = 1, CH_INTL_UNITS_ABBREVIATED = 2 };
void *ch_intl_relative_formatter_create(void *locale, int32_t usesNames, int32_t unitsStyle);
enum {
    CH_INTL_UNIT_YEAR = 0, CH_INTL_UNIT_MONTH, CH_INTL_UNIT_WEEK, CH_INTL_UNIT_DAY,
    CH_INTL_UNIT_HOUR, CH_INTL_UNIT_MINUTE, CH_INTL_UNIT_SECOND,
};
ChText ch_intl_relative_format(void *formatter, int32_t unit, int64_t value);

enum { CH_INTL_IGNORE_CASE = 1, CH_INTL_IGNORE_DIACRITICS = 2, CH_INTL_NUMERIC = 4 };
/* -1, 0, or 1 */
int32_t ch_intl_compare(void *locale, const char *a, size_t aLength, const char *b, size_t bLength, int32_t options);

enum { CH_INTL_GRAPHEMES = 0, CH_INTL_WORDS = 1, CH_INTL_SENTENCES = 2 };
/* Calls `visit` with the ranges (UTF-16) of the segments. The segments of CH_INTL_WORDS do not cover the text between words.
 * The text starts at the UTF-16 offset `start` and has `count` units. */
void ch_intl_segments(void *string, size_t start, size_t count, int32_t kind, void (^visit)(size_t start, size_t count));
void *ch_intl_string_create(const char *text, size_t length, size_t *outUTF16Length);

/* ---- HTTP (AppleFetch.m) ---- */

typedef struct ChHttpRequest {
    const char *url;
    const char *method;
    const char *const *headers; /* names and values in turn */
    size_t headerCount;         /* the count of pairs */
    const uint8_t *body;
    size_t bodyLength;
    int32_t hasBody;
} ChHttpRequest;

typedef struct ChHttpResponse {
    int32_t status;             /* 0: not a response of HTTP */
    const char *url;            /* the URL after all redirects, or NULL */
    const char *const *headers;
    size_t headerCount;
} ChHttpResponse;

/* Starts a request with NSURLSession, and returns its task for `ch_http_cancel` and `ch_apple_release`, or NULL when the URL is
 * not valid. The blocks run on other threads, one after the other. The data of a block is valid during its call.
 * With a session of the host (`session` is an NSURLSession), the blocks run after the end of the response. */
void *ch_http_start(void *session, const ChHttpRequest *request, void (^onResponse)(const ChHttpResponse *response),
                    void (^onData)(const uint8_t *bytes, size_t length), void (^onEnd)(const char *error));
void ch_http_cancel(void *task);

/* ---- Brotli (Brotli.c) ---- */

/* Compresses or decompresses a complete text. Returns a ChZlibStatus. With CH_ZLIB_OK, `*outBytes` is a new buffer for
 * `ch_zlib_free`. `maxOutput` 0 is no limit. */
int32_t ch_apple_brotli(int32_t encodes, const uint8_t *src, size_t length, size_t maxOutput, uint8_t **outBytes, size_t *outLength);

#ifdef __cplusplus
}
#endif

#endif /* __APPLE__ */
#endif /* CHAMOIS_APPLE_H */
