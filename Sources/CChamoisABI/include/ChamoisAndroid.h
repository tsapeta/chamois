/*
 * Platform functions for Android without Foundation (AndroidPlatform.c, AndroidIntl.c, AndroidRegExp.c, AndroidFetch.c).
 * Uses public Android SDK classes (`android.icu.*`, `java.util.regex.Pattern`, `java.net.HttpURLConnection`) via JNI on
 * API 24+, with a `libicu.so` / POSIX fallback when running standalone without a JVM.
 *
 * @ref LLP 0006#start-without-foundation -- Android runtime targets link no Foundation or bundled ICU data
 */
#ifndef CHAMOIS_ANDROID_H
#define CHAMOIS_ANDROID_H

#if defined(__ANDROID__)

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Registers the ART `JavaVM *` for Android Intl, RegExp, IDNA, and HTTP calls. Pass `JavaVM *` from `JNI_OnLoad`. */
void chamois_android_set_java_vm(void *vm);
void *chamois_android_get_java_vm(void);

/* Frees an opaque handle returned by a function in this header. */
void ch_android_release(void *object);

/* ---- Text ---- */

/* UTF-8 text that the caller must free with `free(bytes)`. `bytes` is NULL when there is no text. */
typedef struct ChAndroidText {
    char *bytes;
    size_t length;
} ChAndroidText;

enum {
    CH_ANDROID_NORMALIZE_NFC = 0,
    CH_ANDROID_NORMALIZE_NFD = 1,
    CH_ANDROID_NORMALIZE_NFKC = 2,
    CH_ANDROID_NORMALIZE_NFKD = 3,
};
ChAndroidText ch_android_normalize(const char *text, size_t length, int32_t form);

/* The ASCII form (Punycode / UTS #46) of a domain name for the URL standard. Writes at most `capacity` bytes and returns
 * the full length. `outErrors` is non-zero when the domain is not valid. */
size_t ch_android_domain_to_ascii(const char *domain, size_t length, char *out, size_t capacity, int32_t *outErrors);

/* ---- Intl ---- */

typedef void (*ChAndroidTextVisitor)(const char *text, size_t length, void *context);

ChAndroidText ch_android_intl_current_locale(void);
ChAndroidText ch_android_intl_current_time_zone(void);

enum {
    CH_ANDROID_INTL_LIST_LOCALES = 0,
    CH_ANDROID_INTL_LIST_TIME_ZONES = 1,
    CH_ANDROID_INTL_LIST_CURRENCIES = 2,
};
void ch_android_intl_list(int32_t list, ChAndroidTextVisitor visit, void *context);

void *ch_android_intl_locale_create(const char *identifier);

enum {
    CH_ANDROID_INTL_NAME_LOCALE = 0,
    CH_ANDROID_INTL_NAME_LANGUAGE = 1,
    CH_ANDROID_INTL_NAME_REGION = 2,
    CH_ANDROID_INTL_NAME_SCRIPT = 3,
    CH_ANDROID_INTL_NAME_CURRENCY = 4,
    CH_ANDROID_INTL_NAME_CALENDAR = 5,
};
ChAndroidText ch_android_intl_display_name(void *locale, int32_t kind, const char *code);
ChAndroidText ch_android_intl_change_case(void *locale, const char *text, size_t length, int32_t upper);
/* Sunday is 1. */
void ch_android_intl_week(void *locale, int32_t *outFirstWeekday, int32_t *outMinimumDays);

typedef struct ChAndroidIntlNumberSymbols {
    ChAndroidText decimal, grouping, minus, plus, percent, nan, infinity;
} ChAndroidIntlNumberSymbols;
ChAndroidIntlNumberSymbols ch_android_intl_number_symbols(void *locale);
ChAndroidText ch_android_intl_currency_sample(void *locale, const char *code, ChAndroidText *outSymbol);

enum {
    CH_ANDROID_INTL_STYLE_NONE = 0,
    CH_ANDROID_INTL_STYLE_SHORT = 1,
    CH_ANDROID_INTL_STYLE_MEDIUM = 2,
    CH_ANDROID_INTL_STYLE_LONG = 3,
    CH_ANDROID_INTL_STYLE_FULL = 4,
};
void *ch_android_intl_date_formatter_create(void *locale, const char *calendar, const char *timeZone, int32_t offsetSeconds,
                                            const char *templateText, int32_t dateStyle, int32_t timeStyle);
void *ch_android_intl_date_formatter_for_pattern(void *formatter, const char *pattern);
ChAndroidText ch_android_intl_date_formatter_pattern(void *formatter);
ChAndroidText ch_android_intl_date_format(void *formatter, double secondsSince1970);
ChAndroidText ch_android_intl_date_pattern_from_template(void *locale, const char *templateText);

enum {
    CH_ANDROID_INTL_UNITS_FULL = 0,
    CH_ANDROID_INTL_UNITS_SHORT = 1,
    CH_ANDROID_INTL_UNITS_ABBREVIATED = 2,
};
void *ch_android_intl_relative_formatter_create(void *locale, int32_t usesNames, int32_t unitsStyle);
enum {
    CH_ANDROID_INTL_UNIT_YEAR = 0,
    CH_ANDROID_INTL_UNIT_MONTH = 1,
    CH_ANDROID_INTL_UNIT_WEEK = 2,
    CH_ANDROID_INTL_UNIT_DAY = 3,
    CH_ANDROID_INTL_UNIT_HOUR = 4,
    CH_ANDROID_INTL_UNIT_MINUTE = 5,
    CH_ANDROID_INTL_UNIT_SECOND = 6,
};
ChAndroidText ch_android_intl_relative_format(void *formatter, int32_t unit, int64_t value);

enum {
    CH_ANDROID_INTL_IGNORE_CASE = 1,
    CH_ANDROID_INTL_IGNORE_DIACRITICS = 2,
    CH_ANDROID_INTL_NUMERIC = 4,
};
/* -1, 0, or 1 */
int32_t ch_android_intl_compare(void *locale, const char *a, size_t aLength, const char *b, size_t bLength, int32_t options);

enum {
    CH_ANDROID_INTL_GRAPHEMES = 0,
    CH_ANDROID_INTL_WORDS = 1,
    CH_ANDROID_INTL_SENTENCES = 2,
};
typedef void (*ChAndroidSegmentVisitor)(size_t start, size_t count, void *context);
void *ch_android_intl_string_create(const char *text, size_t length, size_t *outUTF16Length);
void ch_android_intl_segments(void *string, size_t start, size_t count, int32_t kind, ChAndroidSegmentVisitor visit, void *context);

/* ---- HTTP (AndroidFetch.c) ---- */

typedef struct ChAndroidHttpRequest {
    const char *url;
    const char *method;
    const char *const *headers; /* names and values in turn */
    size_t headerCount;         /* number of pairs */
    const uint8_t *body;
    size_t bodyLength;
    int32_t hasBody;
} ChAndroidHttpRequest;

typedef struct ChAndroidHttpResponse {
    int32_t status;             /* 0: not an HTTP response */
    const char *url;            /* final URL after redirects, or NULL */
    const char *const *headers; /* names and values in turn */
    size_t headerCount;
} ChAndroidHttpResponse;

typedef void (*ChAndroidHttpOnResponse)(const ChAndroidHttpResponse *response, void *context);
typedef void (*ChAndroidHttpOnData)(const uint8_t *bytes, size_t length, void *context);
typedef void (*ChAndroidHttpOnEnd)(const char *error, void *context);
typedef void (*ChAndroidHttpOnCleanup)(void *context);

/* Starts an HTTP(S) request on a worker thread. Returns an opaque task handle for `ch_android_http_cancel` and
 * `ch_android_release`, or NULL if the URL is not valid. `onCleanup(context)` runs once after `onEnd` (or if the thread
 * fails to start, `ch_android_http_start` returns NULL without calling `onCleanup`). */
void *ch_android_http_start(const ChAndroidHttpRequest *request, ChAndroidHttpOnResponse onResponse,
                            ChAndroidHttpOnData onData, ChAndroidHttpOnEnd onEnd, ChAndroidHttpOnCleanup onCleanup,
                            void *context);
void ch_android_http_cancel(void *task);

#ifdef __cplusplus
}
#endif

#endif /* __ANDROID__ */
#endif /* CHAMOIS_ANDROID_H */
