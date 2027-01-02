/*
 * Pure C11 ECMA-262 Date calendar math, string parsing, formatting, getters, setters,
 * and interpreter/AOT fast paths (Date.c).
 *
 * Strict-aliasing and Clang UBSan clean (all cage accesses use memcpy).
 */

#include "include/Date.h"
#include "include/Codecs.h"
#include "include/ChamoisPlatform.h"
#include <limits.h>
#include <math.h>
#include <string.h>

static const char CH_DAY_NAMES[7][3] = {
    {'S','u','n'}, {'M','o','n'}, {'T','u','e'}, {'W','e','d'},
    {'T','h','u'}, {'F','r','i'}, {'S','a','t'}
};

static const char CH_MONTH_NAMES[12][3] = {
    {'J','a','n'}, {'F','e','b'}, {'M','a','r'}, {'A','p','r'},
    {'M','a','y'}, {'J','u','n'}, {'J','u','l'}, {'A','u','g'},
    {'S','e','p'}, {'O','c','t'}, {'N','o','v'}, {'D','e','c'}
};

double ch_date_time_clip(double t) {
    if (!isfinite(t) || fabs(t) > 8.64e15) return NAN;
    const double tr = trunc(t);
    return tr == 0.0 ? 0.0 : tr;
}

/* Howard Hinnant Gregorian civil date -> days since 1970-01-01 (month1 in 1..12). */
int64_t ch_date_days_from_civil(int64_t year, int64_t month1, int64_t day) {
    const int64_t y = year - (month1 <= 2 ? 1 : 0);
    const int64_t era = (y >= 0 ? y : y - 399) / 400;
    const int64_t yoe = y - era * 400;
    const int64_t doy = (153 * (month1 + (month1 > 2 ? -3 : 9)) + 2) / 5 + day - 1;
    const int64_t doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

static void ch_date_civil_from_days(int64_t z, int64_t *outYear, int64_t *outMonth0, int64_t *outDay) {
    const int64_t z1 = z + 719468;
    const int64_t era = (z1 >= 0 ? z1 : z1 - 146096) / 146097;
    const int64_t doe = z1 - era * 146097;
    const int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const int64_t y = yoe + era * 400;
    const int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const int64_t mp = (5 * doy + 2) / 153;
    const int64_t d = doy - (153 * mp + 2) / 5 + 1;
    const int64_t m1 = mp + (mp < 10 ? 3 : -9);
    *outYear = y + (m1 <= 2 ? 1 : 0);
    *outMonth0 = m1 - 1;
    *outDay = d;
}

static inline int64_t ch_date_weekday_from_days(int64_t z) {
    return ((z + 4) % 7 + 7) % 7; /* 0=Sun..6=Sat (1970-01-01 is Thu=4) */
}

static inline void ch_date_split_day_time(double t, int64_t *outDayNum, int64_t *outTod) {
    if (!isfinite(t) || fabs(t) > 8.7e15) {
        *outDayNum = 0;
        *outTod = 0;
        return;
    }
    const int64_t ti = (int64_t)trunc(t);
    const int64_t dayNum = ti >= 0 ? ti / 86400000LL : (ti - 86399999LL) / 86400000LL;
    *outDayNum = dayNum;
    *outTod = ti - dayNum * 86400000LL;
}

static inline int ch_date_is_leap_year(int64_t y) {
    return (y % 4 == 0) && ((y % 100 != 0) || (y % 400 == 0));
}

static double ch_date_local_offset_ms(double utcMs) {
    if (!isfinite(utcMs) || fabs(utcMs) > 8.7e15) return 0.0;
    double queryMs = utcMs;
    /* Map timestamps outside safe OS timezone range to an equivalent year in 2000..2027. */
#if defined(_WIN32)
    const int outOfRange = (utcMs < -1.1e13 || utcMs > 6.3e13);
#else
    const int outOfRange = (fabs(utcMs) > 6.3e13);
#endif
    if (outOfRange) {
        int64_t dayNum = 0, tod = 0;
        ch_date_split_day_time(utcMs, &dayNum, &tod);
        int64_t y = 0, m0 = 0, d = 0;
        ch_date_civil_from_days(dayNum, &y, &m0, &d);
        const int leap = ch_date_is_leap_year(y);
        const int64_t jan1Wd = ch_date_weekday_from_days(ch_date_days_from_civil(y, 1, 1));
        static const int64_t nonLeapEquiv[7] = { 2017, 2018, 2019, 2014, 2015, 2021, 2022 };
        static const int64_t leapEquiv[7]    = { 2012, 2024, 2008, 2020, 2004, 2016, 2000 };
        const int64_t eqY = leap ? leapEquiv[jan1Wd] : nonLeapEquiv[jan1Wd];
        const int64_t eqDay = ch_date_days_from_civil(eqY, m0 + 1, d);
        queryMs = (double)eqDay * 86400000.0 + (double)tod;
    }
    const int64_t sec = (int64_t)floor(queryMs / 1000.0);
    return (double)ch_local_time_offset(sec) * 1000.0;
}

static inline double ch_date_local_time(double utcMs) {
    if (!isfinite(utcMs)) return NAN;
    return utcMs + ch_date_local_offset_ms(utcMs);
}

static inline double ch_date_utc_from_local(double localMs) {
    if (!isfinite(localMs) || fabs(localMs) > 8.7e15) return NAN;
    const double off1 = ch_date_local_offset_ms(localMs);
    const double guess = localMs - off1;
    const double off2 = ch_date_local_offset_ms(guess);
    return localMs - off2;
}

static inline double ch_date_make_time(double h, double m, double s, double ms) {
    if (!isfinite(h) || !isfinite(m) || !isfinite(s) || !isfinite(ms)) return NAN;
    return trunc(h) * 3600000.0 + trunc(m) * 60000.0 + trunc(s) * 1000.0 + trunc(ms);
}

static inline double ch_date_make_day(double year, double month, double date) {
    if (!isfinite(year) || !isfinite(month) || !isfinite(date)) return NAN;
    const double y = trunc(year);
    const double m = trunc(month);
    const double dt = trunc(date);
    const double flDiv = floor(m / 12.0);
    const double ym = y + flDiv;
    if (!isfinite(ym) || fabs(ym) > 1e7) return NAN;
    const double mRem = m - flDiv * 12.0;
    const int64_t mn = (((int64_t)mRem % 12) + 12) % 12;
    return (double)ch_date_days_from_civil((int64_t)ym, mn + 1, 1) + dt - 1.0;
}

static inline double ch_date_make_date(double day, double time) {
    if (!isfinite(day) || !isfinite(time)) return NAN;
    return day * 86400000.0 + time;
}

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
) {
    if (!isfinite(year) || !isfinite(month) || !isfinite(day) ||
        !isfinite(hour) || !isfinite(min) || !isfinite(sec) || !isfinite(ms)) {
        return NAN;
    }
    double y = trunc(year);
    if (twoDigitYear && y >= 0.0 && y <= 99.0) y += 1900.0;
    const double d = ch_date_make_day(y, month, day);
    const double t = ch_date_make_time(hour, min, sec, ms);
    const double cal = ch_date_make_date(d, t);
    return isLocal ? ch_date_utc_from_local(cal) : cal;
}

/* ---- Formatting ---- */

static inline char *ch_date_put_u64_padded(char *p, uint64_t v, int minWidth) {
    char rev[24];
    int n = 0;
    if (v == 0u) {
        rev[n++] = '0';
    } else {
        while (v > 0u) {
            rev[n++] = (char)('0' + (v % 10u));
            v /= 10u;
        }
    }
    while (n < minWidth) rev[n++] = '0';
    while (n > 0) *p++ = rev[--n];
    return p;
}

static inline char *ch_date_put_2d(char *p, int64_t v) {
    *p++ = (char)('0' + (v / 10));
    *p++ = (char)('0' + (v % 10));
    return p;
}

static inline char *ch_date_put_3d(char *p, int64_t v) {
    *p++ = (char)('0' + (v / 100));
    *p++ = (char)('0' + ((v / 10) % 10));
    *p++ = (char)('0' + (v % 10));
    return p;
}

static inline char *ch_date_put_year4(char *p, int64_t y) {
    uint64_t mag;
    if (y < 0) {
        *p++ = '-';
        mag = (uint64_t)(-(y + 1)) + 1u;
    } else {
        mag = (uint64_t)y;
    }
    return ch_date_put_u64_padded(p, mag, 4);
}

static inline char *ch_date_put_time(char *p, int64_t tod) {
    p = ch_date_put_2d(p, tod / 3600000LL);
    *p++ = ':';
    p = ch_date_put_2d(p, (tod / 60000LL) % 60LL);
    *p++ = ':';
    p = ch_date_put_2d(p, (tod / 1000LL) % 60LL);
    return p;
}

static inline char *ch_date_put_date_string(char *p, double localMs) {
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(localMs, &dayNum, &tod);
    int64_t y = 0, m0 = 0, d = 0;
    ch_date_civil_from_days(dayNum, &y, &m0, &d);
    const int64_t wd = ch_date_weekday_from_days(dayNum);
    memcpy(p, CH_DAY_NAMES[wd], 3u); p += 3;
    *p++ = ' ';
    memcpy(p, CH_MONTH_NAMES[m0], 3u); p += 3;
    *p++ = ' ';
    p = ch_date_put_2d(p, d);
    *p++ = ' ';
    return ch_date_put_year4(p, y);
}

static inline char *ch_date_put_time_string(char *p, double localMs, double offsetMs) {
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(localMs, &dayNum, &tod);
    p = ch_date_put_time(p, tod);
    const int64_t totalMin = (int64_t)trunc(offsetMs / 60000.0);
    memcpy(p, totalMin < 0 ? " GMT-" : " GMT+", 5u);
    p += 5;
    const int64_t absMin = totalMin < 0 ? -totalMin : totalMin;
    p = ch_date_put_2d(p, absMin / 60);
    p = ch_date_put_2d(p, absMin % 60);
    return p;
}

uint32_t ch_date_format(double utcMs, int32_t kind, char *out64) {
    char *p = out64;
    if (!isfinite(utcMs)) {
        if (kind == CH_DATE_FMT_ISO) return 0u;
        memcpy(out64, "Invalid Date", 12u);
        return 12u;
    }
    switch (kind) {
    case CH_DATE_FMT_ISO: {
        int64_t dayNum = 0, tod = 0;
        ch_date_split_day_time(utcMs, &dayNum, &tod);
        int64_t y = 0, m0 = 0, d = 0;
        ch_date_civil_from_days(dayNum, &y, &m0, &d);
        if (y < 0 || y > 9999) {
            *p++ = y < 0 ? '-' : '+';
            const uint64_t mag = y < 0 ? ((uint64_t)(-(y + 1)) + 1u) : (uint64_t)y;
            p = ch_date_put_u64_padded(p, mag, 6);
        } else {
            p = ch_date_put_u64_padded(p, (uint64_t)y, 4);
        }
        *p++ = '-';
        p = ch_date_put_2d(p, m0 + 1);
        *p++ = '-';
        p = ch_date_put_2d(p, d);
        *p++ = 'T';
        p = ch_date_put_time(p, tod);
        *p++ = '.';
        p = ch_date_put_3d(p, tod % 1000LL);
        *p++ = 'Z';
        return (uint32_t)(p - out64);
    }
    case CH_DATE_FMT_TO_STRING: {
        const double off = ch_date_local_offset_ms(utcMs);
        const double loc = utcMs + off;
        p = ch_date_put_date_string(p, loc);
        *p++ = ' ';
        p = ch_date_put_time_string(p, loc, off);
        return (uint32_t)(p - out64);
    }
    case CH_DATE_FMT_DATE_STRING: {
        const double loc = ch_date_local_time(utcMs);
        p = ch_date_put_date_string(p, loc);
        return (uint32_t)(p - out64);
    }
    case CH_DATE_FMT_TIME_STRING: {
        const double off = ch_date_local_offset_ms(utcMs);
        p = ch_date_put_time_string(p, utcMs + off, off);
        return (uint32_t)(p - out64);
    }
    case CH_DATE_FMT_UTC_STRING: {
        int64_t dayNum = 0, tod = 0;
        ch_date_split_day_time(utcMs, &dayNum, &tod);
        int64_t y = 0, m0 = 0, d = 0;
        ch_date_civil_from_days(dayNum, &y, &m0, &d);
        const int64_t wd = ch_date_weekday_from_days(dayNum);
        memcpy(p, CH_DAY_NAMES[wd], 3u); p += 3;
        *p++ = ',';
        *p++ = ' ';
        p = ch_date_put_2d(p, d);
        *p++ = ' ';
        memcpy(p, CH_MONTH_NAMES[m0], 3u); p += 3;
        *p++ = ' ';
        p = ch_date_put_year4(p, y);
        *p++ = ' ';
        p = ch_date_put_time(p, tod);
        memcpy(p, " GMT", 4u); p += 4;
        return (uint32_t)(p - out64);
    }
    default:
        return 0u;
    }
}

/* ---- Parsing ---- */

static inline int ch_date_read_digits(const uint8_t *p, size_t len, size_t idx, size_t count, int64_t *out) {
    if (idx + count > len) return 0;
    int64_t v = 0;
    for (size_t k = 0u; k < count; k++) {
        const uint8_t b = p[idx + k];
        if (b < '0' || b > '9') return 0;
        v = v * 10 + (int64_t)(b - '0');
    }
    *out = v;
    return 1;
}

static double ch_date_parse_iso(const uint8_t *bytes, size_t len) {
    const uint8_t *p = bytes;
    while (len > 0u && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) { p++; len--; }
    while (len > 0u && (p[len - 1u] == ' ' || p[len - 1u] == '\t' || p[len - 1u] == '\n' || p[len - 1u] == '\r')) { len--; }
    if (len < 4u) return NAN;

    size_t idx = 0u;
    int64_t year = 0;
    if (p[0] == '+' || p[0] == '-') {
        const int neg = (p[0] == '-');
        int64_t y6 = 0;
        if (!ch_date_read_digits(p, len, 1u, 6u, &y6)) return NAN;
        if (neg && y6 == 0) return NAN;
        year = neg ? -y6 : y6;
        idx = 7u;
    } else {
        if (!ch_date_read_digits(p, len, 0u, 4u, &year)) return NAN;
        idx = 4u;
    }

    int64_t month = 1;
    int64_t day = 1;
    if (idx < len && p[idx] == '-') {
        if (!ch_date_read_digits(p, len, idx + 1u, 2u, &month) || month < 1 || month > 12) return NAN;
        idx += 3u;
        if (idx < len && p[idx] == '-') {
            if (!ch_date_read_digits(p, len, idx + 1u, 2u, &day) || day < 1 || day > 31) return NAN;
            idx += 3u;
        }
    }

    if (idx == len) {
        return ch_date_time_clip((double)ch_date_days_from_civil(year, month, day) * 86400000.0);
    }

    if (p[idx] != 'T' && p[idx] != 't') return NAN;
    idx += 1u;

    int64_t hh = 0, mm = 0;
    if (!ch_date_read_digits(p, len, idx, 2u, &hh) || idx + 2u >= len || p[idx + 2u] != ':' ||
        !ch_date_read_digits(p, len, idx + 3u, 2u, &mm) || hh > 24 || mm > 59) {
        return NAN;
    }
    idx += 5u;

    int64_t ss = 0, ms = 0;
    if (idx < len && p[idx] == ':') {
        if (!ch_date_read_digits(p, len, idx + 1u, 2u, &ss) || ss > 59) return NAN;
        idx += 3u;
        if (idx < len && p[idx] == '.') {
            idx += 1u;
            int64_t frac = 0;
            int digits = 0;
            while (idx < len && p[idx] >= '0' && p[idx] <= '9') {
                if (digits < 3) {
                    frac = frac * 10 + (int64_t)(p[idx] - '0');
                    digits++;
                }
                idx++;
            }
            if (digits == 0) return NAN;
            while (digits < 3) { frac *= 10; digits++; }
            ms = frac;
        }
    }
    if (hh == 24 && (mm != 0 || ss != 0 || ms != 0)) return NAN;

    if (idx < len) {
        int64_t tzOffsetMs = 0;
        if (p[idx] == 'Z' || p[idx] == 'z') {
            idx += 1u;
        } else if (p[idx] == '+' || p[idx] == '-') {
            const int64_t sign = (p[idx] == '-') ? -1 : 1;
            idx += 1u;
            int64_t tzh = 0, tzm = 0;
            if (!ch_date_read_digits(p, len, idx, 2u, &tzh) || tzh > 23) return NAN;
            idx += 2u;
            if (idx < len && p[idx] == ':') idx += 1u;
            if (!ch_date_read_digits(p, len, idx, 2u, &tzm) || tzm > 59) return NAN;
            idx += 2u;
            tzOffsetMs = sign * (tzh * 60 + tzm) * 60000LL;
        } else {
            return NAN;
        }
        if (idx != len) return NAN;
        const int64_t days = ch_date_days_from_civil(year, month, day);
        const double utcMs = (double)days * 86400000.0 + (double)((hh * 3600 + mm * 60 + ss) * 1000 + ms - tzOffsetMs);
        return ch_date_time_clip(utcMs);
    }

    const int64_t days = ch_date_days_from_civil(year, month, day);
    const double localMs = (double)days * 86400000.0 + (double)((hh * 3600 + mm * 60 + ss) * 1000 + ms);
    return ch_date_time_clip(ch_date_utc_from_local(localMs));
}

static inline uint8_t ch_ascii_lower(uint8_t c) {
    return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + 32u) : c;
}

static int ch_date_parse_month_abbr(const uint8_t *s, size_t len) {
    if (len != 3u) return 0;
    const uint8_t a = ch_ascii_lower(s[0]);
    const uint8_t b = ch_ascii_lower(s[1]);
    const uint8_t c = ch_ascii_lower(s[2]);
    for (int m = 0; m < 12; m++) {
        if (a == (uint8_t)(CH_MONTH_NAMES[m][0] + 32) &&
            b == (uint8_t)CH_MONTH_NAMES[m][1] &&
            c == (uint8_t)CH_MONTH_NAMES[m][2]) {
            return m + 1;
        }
    }
    return 0;
}

static int ch_date_is_weekday_abbr(const uint8_t *s, size_t len) {
    if (len != 3u) return 0;
    const uint8_t a = ch_ascii_lower(s[0]);
    const uint8_t b = ch_ascii_lower(s[1]);
    const uint8_t c = ch_ascii_lower(s[2]);
    for (int w = 0; w < 7; w++) {
        if (a == (uint8_t)(CH_DAY_NAMES[w][0] + 32) &&
            b == (uint8_t)CH_DAY_NAMES[w][1] &&
            c == (uint8_t)CH_DAY_NAMES[w][2]) {
            return 1;
        }
    }
    return 0;
}

static int ch_date_parse_signed_i64(const uint8_t *s, size_t len, int64_t *out) {
    if (len == 0u) return 0;
    size_t i = 0u;
    int neg = 0;
    if (s[0] == '+' || s[0] == '-') {
        neg = (s[0] == '-');
        i = 1u;
        if (i >= len) return 0;
    }
    uint64_t acc = 0u;
    const uint64_t limit = neg ? ((uint64_t)INT64_MAX + 1u) : (uint64_t)INT64_MAX;
    for (; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return 0;
        const uint64_t d = (uint64_t)(s[i] - '0');
        if (acc > (limit - d) / 10u) return 0;
        acc = acc * 10u + d;
    }
    if (neg) {
        *out = acc == ((uint64_t)INT64_MAX + 1u) ? INT64_MIN : -(int64_t)acc;
    } else {
        *out = (int64_t)acc;
    }
    return 1;
}

typedef struct {
    const uint8_t *ptr;
    size_t len;
} ChDateTok;

static double ch_date_parse_legacy(const uint8_t *bytes, size_t len) {
    size_t start = 0u, end = len;
    ch_str_trim_bounds(bytes, len, 1, 1, &start, &end);
    if (start >= end) return NAN;

    const uint8_t *s = bytes + start;
    size_t sLen = end - start;
    const uint8_t *paren = (const uint8_t *)memchr(s, '(', sLen);
    if (paren != NULL) {
        sLen = (size_t)(paren - s);
        size_t tStart = 0u, tEnd = sLen;
        ch_str_trim_bounds(s, sLen, 0, 1, &tStart, &tEnd);
        sLen = tEnd;
    }

    ChDateTok toks[16];
    size_t nToks = 0u;
    size_t pos = 0u;
    while (pos < sLen) {
        while (pos < sLen && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == ',')) pos++;
        if (pos >= sLen) break;
        const size_t t0 = pos;
        while (pos < sLen && s[pos] != ' ' && s[pos] != '\t' && s[pos] != ',') pos++;
        if (nToks < 16u) {
            toks[nToks].ptr = s + t0;
            toks[nToks].len = pos - t0;
            nToks++;
        }
    }
    if (nToks < 3u) return NAN;

    size_t i = 0u;
    if (ch_date_is_weekday_abbr(toks[0].ptr, toks[0].len)) i = 1u;
    if (i + 2u >= nToks) return NAN;

    int64_t year = 0, month = 0, day = 0;
    int mTry = ch_date_parse_month_abbr(toks[i].ptr, toks[i].len);
    if (mTry > 0 &&
        ch_date_parse_signed_i64(toks[i + 1u].ptr, toks[i + 1u].len, &day) &&
        ch_date_parse_signed_i64(toks[i + 2u].ptr, toks[i + 2u].len, &year)) {
        month = (int64_t)mTry;
        i += 3u;
    } else if (ch_date_parse_signed_i64(toks[i].ptr, toks[i].len, &day) &&
               (mTry = ch_date_parse_month_abbr(toks[i + 1u].ptr, toks[i + 1u].len)) > 0 &&
               ch_date_parse_signed_i64(toks[i + 2u].ptr, toks[i + 2u].len, &year)) {
        month = (int64_t)mTry;
        i += 3u;
    } else {
        return NAN;
    }
    if (day < 1 || day > 31) return NAN;
    /* Reject years far outside ECMA-262 range before days_from_civil to avoid int64 overflow. */
    if (year < -10000000 || year > 10000000) return NAN;

    int64_t hh = 0, mm = 0, ss = 0;
    int hasTz = 0;
    int64_t tzOffsetMs = 0;

    if (i < nToks) {
        ChDateTok tParts[4];
        size_t nT = 0u;
        size_t tp = 0u;
        const uint8_t *tPtr = toks[i].ptr;
        const size_t tLen = toks[i].len;
        while (tp < tLen) {
            while (tp < tLen && tPtr[tp] == ':') tp++;
            if (tp >= tLen) break;
            const size_t p0 = tp;
            while (tp < tLen && tPtr[tp] != ':') tp++;
            if (nT < 4u) {
                tParts[nT].ptr = tPtr + p0;
                tParts[nT].len = tp - p0;
                nT++;
            }
        }
        int64_t hVal = 0, mVal = 0;
        if (nT >= 2u &&
            ch_date_parse_signed_i64(tParts[0].ptr, tParts[0].len, &hVal) &&
            ch_date_parse_signed_i64(tParts[1].ptr, tParts[1].len, &mVal) &&
            hVal >= 0 && hVal <= 24 && mVal >= 0 && mVal <= 59) {
            hh = hVal;
            mm = mVal;
            if (nT >= 3u) {
                int64_t sVal = 0;
                if (ch_date_parse_signed_i64(tParts[2].ptr, tParts[2].len, &sVal) &&
                    sVal >= 0 && sVal <= 59) {
                    ss = sVal;
                }
            }
            i += 1u;
        }
    }

    if (i < nToks) {
        const uint8_t *tz = toks[i].ptr;
        const size_t tzLen = toks[i].len;
        uint8_t up[16];
        const size_t uLen = tzLen < sizeof(up) ? tzLen : sizeof(up);
        for (size_t k = 0u; k < uLen; k++) {
            const uint8_t c = tz[k];
            up[k] = (c >= 'a' && c <= 'z') ? (uint8_t)(c - 32u) : c;
        }
        if ((tzLen == 3u && (memcmp(up, "GMT", 3u) == 0 || memcmp(up, "UTC", 3u) == 0)) ||
            (tzLen == 1u && up[0] == 'Z')) {
            hasTz = 1;
            tzOffsetMs = 0;
        } else if (tzLen >= 4u &&
                   (memcmp(up, "GMT+", 4u) == 0 || memcmp(up, "GMT-", 4u) == 0 ||
                    memcmp(up, "UTC+", 4u) == 0 || memcmp(up, "UTC-", 4u) == 0)) {
            int64_t sign = 1;
            for (size_t k = 0u; k < tzLen; k++) {
                if (tz[k] == '-') { sign = -1; break; }
            }
            uint8_t digs[8];
            size_t nDigs = 0u;
            for (size_t k = 4u; k < tzLen; k++) {
                if (tz[k] >= '0' && tz[k] <= '9') {
                    if (nDigs < sizeof(digs)) digs[nDigs] = tz[k];
                    nDigs++;
                }
            }
            if (nDigs == 4u) {
                int64_t tzh = 0, tzm = 0;
                if (ch_date_read_digits(digs, 4u, 0u, 2u, &tzh) &&
                    ch_date_read_digits(digs, 4u, 2u, 2u, &tzm)) {
                    hasTz = 1;
                    tzOffsetMs = sign * (tzh * 60 + tzm) * 60000LL;
                }
            } else if (nDigs == 2u) {
                int64_t tzh = 0;
                if (ch_date_read_digits(digs, 2u, 0u, 2u, &tzh)) {
                    hasTz = 1;
                    tzOffsetMs = sign * tzh * 3600000LL;
                }
            }
        } else if (tzLen == 5u && (tz[0] == '+' || tz[0] == '-')) {
            int64_t tzh = 0, tzm = 0;
            if (ch_date_read_digits(tz, 5u, 1u, 2u, &tzh) &&
                ch_date_read_digits(tz, 5u, 3u, 2u, &tzm)) {
                const int64_t sign = (tz[0] == '-') ? -1 : 1;
                hasTz = 1;
                tzOffsetMs = sign * (tzh * 60 + tzm) * 60000LL;
            }
        }
    }

    const int64_t days = ch_date_days_from_civil(year, month, day);
    const double baseMs = (double)days * 86400000.0 + (double)((hh * 3600 + mm * 60 + ss) * 1000);
    if (hasTz) {
        return ch_date_time_clip(baseMs - (double)tzOffsetMs);
    }
    return ch_date_time_clip(ch_date_utc_from_local(baseMs));
}

double ch_date_parse_bytes(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0u) return NAN;
    const double isoRes = ch_date_parse_iso(bytes, len);
    if (isfinite(isoRes)) return isoRes;
    return ch_date_parse_legacy(bytes, len);
}

/* ---- Getters & Setters ---- */

double ch_date_get_field(double utcMs, int32_t field, int32_t isUTC) {
    if (!isfinite(utcMs)) return NAN;
    if (field == CH_DATE_FIELD_TZ_OFFSET) {
        const double offMin = -ch_date_local_offset_ms(utcMs) / 60000.0;
        return offMin == 0.0 ? 0.0 : offMin;
    }
    const double t = isUTC ? utcMs : ch_date_local_time(utcMs);
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(t, &dayNum, &tod);
    switch (field) {
    case CH_DATE_FIELD_HOURS:        return (double)(tod / 3600000LL);
    case CH_DATE_FIELD_MINUTES:      return (double)((tod / 60000LL) % 60LL);
    case CH_DATE_FIELD_SECONDS:      return (double)((tod / 1000LL) % 60LL);
    case CH_DATE_FIELD_MILLISECONDS: return (double)(tod % 1000LL);
    case CH_DATE_FIELD_DAY:          return (double)ch_date_weekday_from_days(dayNum);
    default: {
        int64_t y = 0, m0 = 0, d = 0;
        ch_date_civil_from_days(dayNum, &y, &m0, &d);
        if (field == CH_DATE_FIELD_FULL_YEAR) return (double)y;
        if (field == CH_DATE_FIELD_YEAR)      return (double)(y - 1900);
        if (field == CH_DATE_FIELD_MONTH)     return (double)m0;
        if (field == CH_DATE_FIELD_DATE)      return (double)d;
        return NAN;
    }
    }
}

double ch_date_set_time_fields(
    double rawMs,
    int32_t isUTC,
    int32_t firstField,
    const double *vals,
    uint32_t count
) {
    if (!isfinite(rawMs)) return NAN;
    const double t = isUTC ? rawMs : ch_date_local_time(rawMs);
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(t, &dayNum, &tod);
    double f[4] = {
        (double)(tod / 3600000LL),
        (double)((tod / 60000LL) % 60LL),
        (double)((tod / 1000LL) % 60LL),
        (double)(tod % 1000LL)
    };
    if (count == 0u) {
        if (firstField >= 0 && firstField < 4) f[firstField] = NAN;
    } else {
        for (uint32_t i = 0u; i < count && (firstField + (int32_t)i) < 4; i++) {
            f[firstField + (int32_t)i] = vals[i];
        }
    }
    const double newT = ch_date_make_date((double)dayNum, ch_date_make_time(f[0], f[1], f[2], f[3]));
    return isUTC ? newT : ch_date_utc_from_local(newT);
}

double ch_date_set_date_fields(
    double rawMs,
    int32_t isUTC,
    int32_t firstField,
    int32_t allowNaNBase,
    const double *vals,
    uint32_t count
) {
    double t;
    if (!isfinite(rawMs)) {
        if (!allowNaNBase) return NAN;
        t = 0.0;
    } else {
        t = isUTC ? rawMs : ch_date_local_time(rawMs);
    }
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(t, &dayNum, &tod);
    int64_t cy = 0, cm0 = 0, cd = 0;
    ch_date_civil_from_days(dayNum, &cy, &cm0, &cd);
    double f[3] = { (double)cy, (double)cm0, (double)cd };
    if (count == 0u) {
        if (firstField >= 0 && firstField < 3) f[firstField] = NAN;
    } else {
        for (uint32_t i = 0u; i < count && (firstField + (int32_t)i) < 3; i++) {
            f[firstField + (int32_t)i] = vals[i];
        }
    }
    const double newT = ch_date_make_date(ch_date_make_day(f[0], f[1], f[2]), (double)tod);
    return isUTC ? newT : ch_date_utc_from_local(newT);
}

double ch_date_set_year(double rawMs, double yNum) {
    if (isnan(yNum)) return NAN;
    const double t = isfinite(rawMs) ? ch_date_local_time(rawMs) : 0.0;
    int64_t dayNum = 0, tod = 0;
    ch_date_split_day_time(t, &dayNum, &tod);
    int64_t cy = 0, cm0 = 0, cd = 0;
    ch_date_civil_from_days(dayNum, &cy, &cm0, &cd);
    double y = trunc(yNum);
    if (y >= 0.0 && y <= 99.0) y += 1900.0;
    const double newT = ch_date_make_date(ch_date_make_day(y, (double)cm0, (double)cd), (double)tod);
    return ch_date_utc_from_local(newT);
}

/* ---- Interpreter / AOT Fast Paths ---- */

int ch_date_parse_fast(const uint8_t *cage, uint64_t arg0, uint64_t *out) {
    if (!ch_is_string(arg0)) return 0;
    const uint32_t off = ch_as_ptr(arg0);
    if (off == 0u) return 0;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    const uint8_t *p = NULL;
    if (hdr.kind == CH_CELL_STRING_INLINE) {
        p = cage + off + sizeof(ChStringInlineCell);
    } else if (hdr.kind == CH_CELL_STRING_EXT) {
        ChStringExternalCell ext;
        memcpy(&ext, cage + off, sizeof(ext));
        p = ext.ptr;
    } else {
        return 0;
    }
    if (p == NULL && hdr.extra > 0u) return 0;
    const double ms = ch_date_parse_bytes(p, hdr.extra);
    *out = ch_f64_to_u64(ms);
    return 1;
}

int ch_date_to_iso_fast(ChVmState *vm, uint64_t thisVal, uint64_t *out) {
    if (vm->gcStress != 0 || !ch_is_object(thisVal)) return 0;
    const uint32_t off = ch_as_ptr(thisVal);
    if (off == 0u) return 0;
    uint8_t *const cage = vm->cageBase;
    ChCellHeader hdr;
    memcpy(&hdr, cage + off, sizeof(hdr));
    if (hdr.kind != CH_CELL_OBJECT || hdr.extra != vm->dateShapeId || hdr.aux < 1u) return 0;
    uint32_t sv = 0u;
    memcpy(&sv, cage + off + sizeof(ChObjectCell), 4u);
    const uint64_t val = ch_unpack_sv(cage, sv);
    if (!ch_is_number(val)) return 0;
    const double ms = ch_u64_to_f64(val);
    char buf[64];
    const uint32_t len = ch_date_format(ms, CH_DATE_FMT_ISO, buf);
    if (len == 0u) return 0; /* Non-finite Date: let Swift throw RangeError */
    const uint32_t sz = (uint32_t)((sizeof(ChStringInlineCell) + (size_t)len + 7u) & ~(size_t)7u);
    const uint32_t dstOff = vm->nurseryPtr;
    if (dstOff + sz > vm->nurseryEnd || dstOff + sz < dstOff) return 0;
    vm->nurseryPtr = dstOff + sz;
    ChStringInlineCell sc = { { CH_CELL_STRING_INLINE, (uint8_t)(CH_FLAG_ASCII | vm->allocFlags), 0u, len }, 0u, 0u };
    memcpy(cage + dstOff, &sc, sizeof(sc));
    memcpy(cage + dstOff + sizeof(ChStringInlineCell), buf, len);
    *out = CH_PTAG_STRING | (uint64_t)dstOff;
    return 1;
}
