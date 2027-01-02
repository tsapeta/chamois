/*
 * Pure C11 ECMA-262 Date calendar math, string parsing, formatting, getters, setters,
 * and interpreter/AOT fast paths (Date.h / Date.c).
 */
#ifndef CHAMOIS_DATE_H
#define CHAMOIS_DATE_H

#include <stddef.h>
#include <stdint.h>
#include "DispatchABI.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    CH_DATE_FIELD_FULL_YEAR = 0,
    CH_DATE_FIELD_YEAR = 1,
    CH_DATE_FIELD_MONTH = 2,
    CH_DATE_FIELD_DATE = 3,
    CH_DATE_FIELD_DAY = 4,
    CH_DATE_FIELD_HOURS = 5,
    CH_DATE_FIELD_MINUTES = 6,
    CH_DATE_FIELD_SECONDS = 7,
    CH_DATE_FIELD_MILLISECONDS = 8,
    CH_DATE_FIELD_TZ_OFFSET = 9
} ChDateField;

typedef enum {
    CH_DATE_FMT_ISO = 0,
    CH_DATE_FMT_TO_STRING = 1,
    CH_DATE_FMT_DATE_STRING = 2,
    CH_DATE_FMT_TIME_STRING = 3,
    CH_DATE_FMT_UTC_STRING = 4
} ChDateFormatKind;

/* ECMA-262 TimeClip: finite |t| <= 8.64e15 truncated with -0 normalized to +0, else NaN. */
double ch_date_time_clip(double t);

/* Pure-integer Gregorian civil date <-> days since 1970-01-01 (month is 1..12). */
int64_t ch_date_days_from_civil(int64_t year, int64_t month1, int64_t day);

/* Converts calendar components to UTC milliseconds (unclipped). When isLocal != 0, converts local -> UTC. */
double ch_date_make_calendar_ms(
    double year,
    double month,
    double day,
    double hour,
    double min,
    double sec,
    double ms,
    int twoDigitYear,
    int isLocal
);

/* Full ECMA-262 Date.parse on WTF-8 bytes (ISO-8601 + RFC 2822 / Date.prototype.toString). */
double ch_date_parse_bytes(const uint8_t *bytes, size_t len);

/* Formats a Date time value into out64 (must be >= 64 bytes).
 * Returns byte length written, or 0 when kind == CH_DATE_FMT_ISO and utcMs is non-finite. */
uint32_t ch_date_format(double utcMs, int32_t kind, char *out64);

/* Reads a Date component (ChDateField) in UTC or local time. Returns NaN when utcMs is non-finite. */
double ch_date_get_field(double utcMs, int32_t field, int32_t isUTC);

/* Computes the new unclipped UTC ms for setMilliseconds/setSeconds/setMinutes/setHours (UTC or local).
 * firstField: 0=hour, 1=min, 2=sec, 3=ms. Returns NaN if rawMs is non-finite. */
double ch_date_set_time_fields(
    double rawMs,
    int32_t isUTC,
    int32_t firstField,
    const double *vals,
    uint32_t count
);

/* Computes the new unclipped UTC ms for setFullYear/setMonth/setDate (UTC or local).
 * firstField: 0=year, 1=month, 2=date. */
double ch_date_set_date_fields(
    double rawMs,
    int32_t isUTC,
    int32_t firstField,
    int32_t allowNaNBase,
    const double *vals,
    uint32_t count
);

/* Computes the new unclipped UTC ms for Annex B Date.prototype.setYear. */
double ch_date_set_year(double rawMs, double yNum);

/* Interpreter/AOT fast path for Date.parse(str). Returns 1 if handled, 0 to fall back to Swift. */
int ch_date_parse_fast(const uint8_t *cage, uint64_t arg0, uint64_t *out);

/* Interpreter/AOT fast path for Date.prototype.toISOString(). Returns 1 if handled, 0 to fall back to Swift. */
int ch_date_to_iso_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_DATE_H */
