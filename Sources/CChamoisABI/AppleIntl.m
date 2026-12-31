// @ref LLP 0006#program-start -- No code can link Foundation, because it takes about a third of the start time of a program
//
// The functions of Foundation for `Intl`, for text in the language of a locale, and for the Unicode normalization forms
// (IntlHost.swift).
#include "AppleFrameworks.h"

#if defined(__APPLE__)
#include "ChamoisApple.h"
#import <stdlib.h>
#import <string.h>

static ChText ch_text(NSString *string) {
    ChText result = { NULL, 0 };
    if (!string) return result;
    NSUInteger capacity = [string maximumLengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    result.bytes = malloc(capacity + 1);
    if (!result.bytes) abort();
    NSUInteger length = 0;
    [string getBytes:result.bytes maxLength:capacity usedLength:&length encoding:NSUTF8StringEncoding
             options:NSStringEncodingConversionAllowLossy range:NSMakeRange(0, string.length) remainingRange:NULL];
    result.bytes[length] = 0;
    result.length = length;
    return result;
}

ChText ch_apple_normalize(const char *text, size_t length, int32_t form) {
    @autoreleasepool {
        NSString *string = ch_apple_string_with_length(text, length);
        switch (form) {
        case CH_NORMALIZE_NFD: return ch_text(string.decomposedStringWithCanonicalMapping);
        case CH_NORMALIZE_NFKC: return ch_text(string.precomposedStringWithCompatibilityMapping);
        case CH_NORMALIZE_NFKD: return ch_text(string.decomposedStringWithCompatibilityMapping);
        default: return ch_text(string.precomposedStringWithCanonicalMapping);
        }
    }
}

// ---- Locales ----

ChText ch_intl_current_locale(void) {
    @autoreleasepool { return ch_text([CH_CLASS(NSLocale) currentLocale].localeIdentifier); }
}

ChText ch_intl_current_time_zone(void) {
    @autoreleasepool { return ch_text([CH_CLASS(NSTimeZone) systemTimeZone].name); }
}

void ch_intl_list(int32_t list, ChTextVisitor visit) {
    @autoreleasepool {
        NSArray<NSString *> *items;
        switch (list) {
        case CH_INTL_LIST_LOCALES: items = [CH_CLASS(NSLocale) availableLocaleIdentifiers]; break;
        case CH_INTL_LIST_TIME_ZONES: items = [CH_CLASS(NSTimeZone) knownTimeZoneNames]; break;
        default: items = [CH_CLASS(NSLocale) ISOCurrencyCodes]; break;
        }
        for (NSString *item in items) {
            const char *text = item.UTF8String;
            if (text) visit(text, strlen(text));
        }
    }
}

void *ch_intl_locale_create(const char *identifier) {
    @autoreleasepool { return (__bridge_retained void *)[[CH_CLASS(NSLocale) alloc] initWithLocaleIdentifier:ch_apple_string(identifier)]; }
}

/* The calendar of Foundation for an identifier of Unicode, or nil. */
static NSCalendarIdentifier ch_calendar_identifier(const char *name) {
#define CH_CALENDAR(text, constant) if (strcmp(name, text) == 0) return CH_CONSTANT(constant);
    CH_CALENDAR("gregory", NSCalendarIdentifierGregorian)
    CH_CALENDAR("gregorian", NSCalendarIdentifierGregorian)
    CH_CALENDAR("buddhist", NSCalendarIdentifierBuddhist)
    CH_CALENDAR("chinese", NSCalendarIdentifierChinese)
    CH_CALENDAR("coptic", NSCalendarIdentifierCoptic)
    CH_CALENDAR("ethiopic", NSCalendarIdentifierEthiopicAmeteMihret)
    CH_CALENDAR("ethioaa", NSCalendarIdentifierEthiopicAmeteAlem)
    CH_CALENDAR("hebrew", NSCalendarIdentifierHebrew)
    CH_CALENDAR("indian", NSCalendarIdentifierIndian)
    CH_CALENDAR("islamic", NSCalendarIdentifierIslamic)
    CH_CALENDAR("islamic-civil", NSCalendarIdentifierIslamicCivil)
    CH_CALENDAR("islamic-tbla", NSCalendarIdentifierIslamicTabular)
    CH_CALENDAR("islamic-umalqura", NSCalendarIdentifierIslamicUmmAlQura)
    CH_CALENDAR("iso8601", NSCalendarIdentifierISO8601)
    CH_CALENDAR("japanese", NSCalendarIdentifierJapanese)
    CH_CALENDAR("persian", NSCalendarIdentifierPersian)
    CH_CALENDAR("roc", NSCalendarIdentifierRepublicOfChina)
#undef CH_CALENDAR
    return nil;
}

ChText ch_intl_display_name(void *locale, int32_t kind, const char *code) {
    @autoreleasepool {
        NSLocale *names = (__bridge NSLocale *)locale;
        NSString *text = ch_apple_string(code);
        switch (kind) {
        case CH_INTL_NAME_LOCALE: return ch_text([names localizedStringForLocaleIdentifier:text]);
        case CH_INTL_NAME_LANGUAGE: return ch_text([names localizedStringForLanguageCode:text]);
        case CH_INTL_NAME_REGION: return ch_text([names localizedStringForCountryCode:text]);
        case CH_INTL_NAME_SCRIPT: return ch_text([names localizedStringForScriptCode:text]);
        case CH_INTL_NAME_CURRENCY: return ch_text([names localizedStringForCurrencyCode:text]);
        default: {
            NSCalendarIdentifier calendar = ch_calendar_identifier(code);
            return ch_text(calendar ? [names localizedStringForCalendarIdentifier:calendar] : nil);
        }
        }
    }
}

ChText ch_intl_change_case(void *locale, const char *text, size_t length, int32_t upper) {
    @autoreleasepool {
        NSString *string = ch_apple_string_with_length(text, length);
        NSLocale *language = (__bridge NSLocale *)locale;
        return ch_text(upper ? [string uppercaseStringWithLocale:language] : [string lowercaseStringWithLocale:language]);
    }
}

void ch_intl_week(void *locale, int32_t *outFirstWeekday, int32_t *outMinimumDays) {
    @autoreleasepool {
        NSCalendar *calendar = [CH_CLASS(NSCalendar) calendarWithIdentifier:CH_CONSTANT(NSCalendarIdentifierGregorian)];
        calendar.locale = (__bridge NSLocale *)locale;
        *outFirstWeekday = (int32_t)calendar.firstWeekday;
        *outMinimumDays = (int32_t)calendar.minimumDaysInFirstWeek;
    }
}

// ---- Numbers ----

ChIntlNumberSymbols ch_intl_number_symbols(void *locale) {
    @autoreleasepool {
        NSNumberFormatter *formatter = [[CH_CLASS(NSNumberFormatter) alloc] init];
        formatter.locale = (__bridge NSLocale *)locale;
        ChIntlNumberSymbols result = {
            .decimal = ch_text(formatter.decimalSeparator),
            .grouping = ch_text(formatter.groupingSeparator),
            .minus = ch_text(formatter.minusSign),
            .plus = ch_text(formatter.plusSign),
            .percent = ch_text(formatter.percentSymbol),
            .nan = ch_text(formatter.notANumberSymbol),
            .infinity = ch_text(formatter.positiveInfinitySymbol),
        };
        return result;
    }
}

ChText ch_intl_currency_sample(void *locale, const char *code, ChText *outSymbol) {
    @autoreleasepool {
        NSNumberFormatter *formatter = [[CH_CLASS(NSNumberFormatter) alloc] init];
        formatter.locale = (__bridge NSLocale *)locale;
        formatter.numberStyle = NSNumberFormatterCurrencyStyle;
        formatter.currencyCode = ch_apple_string(code);
        *outSymbol = ch_text(formatter.currencySymbol);
        return ch_text([formatter stringFromNumber:[CH_CLASS(NSNumber) numberWithInt:1]]);
    }
}

// ---- Dates ----

static NSDateFormatterStyle ch_date_style(int32_t style) {
    switch (style) {
    case CH_INTL_STYLE_SHORT: return NSDateFormatterShortStyle;
    case CH_INTL_STYLE_MEDIUM: return NSDateFormatterMediumStyle;
    case CH_INTL_STYLE_LONG: return NSDateFormatterLongStyle;
    case CH_INTL_STYLE_FULL: return NSDateFormatterFullStyle;
    default: return NSDateFormatterNoStyle;
    }
}

void *ch_intl_date_formatter_create(void *locale, const char *calendar, const char *timeZone, int32_t offsetSeconds,
                                    const char *templateText, int32_t dateStyle, int32_t timeStyle) {
    @autoreleasepool {
        NSLocale *language = (__bridge NSLocale *)locale;
        NSTimeZone *zone = timeZone ? [CH_CLASS(NSTimeZone) timeZoneWithName:ch_apple_string(timeZone)]
                                    : [CH_CLASS(NSTimeZone) timeZoneForSecondsFromGMT:offsetSeconds];
        if (!zone) zone = [CH_CLASS(NSTimeZone) systemTimeZone];
        NSCalendarIdentifier identifier = ch_calendar_identifier(calendar);
        NSCalendar *days = [CH_CLASS(NSCalendar) calendarWithIdentifier:identifier ? identifier : CH_CONSTANT(NSCalendarIdentifierGregorian)];
        days.locale = language;
        days.timeZone = zone;
        NSDateFormatter *formatter = [[CH_CLASS(NSDateFormatter) alloc] init];
        formatter.locale = language;
        formatter.timeZone = zone;
        formatter.calendar = days;
        if (templateText) {
            [formatter setLocalizedDateFormatFromTemplate:ch_apple_string(templateText)];
        } else {
            formatter.dateStyle = ch_date_style(dateStyle);
            formatter.timeStyle = ch_date_style(timeStyle);
        }
        return (__bridge_retained void *)formatter;
    }
}

void *ch_intl_date_formatter_for_pattern(void *formatter, const char *pattern) {
    @autoreleasepool {
        NSDateFormatter *source = (__bridge NSDateFormatter *)formatter;
        NSDateFormatter *result = [[CH_CLASS(NSDateFormatter) alloc] init];
        result.locale = source.locale;
        result.timeZone = source.timeZone;
        result.calendar = source.calendar;
        result.dateFormat = ch_apple_string(pattern);
        return (__bridge_retained void *)result;
    }
}

ChText ch_intl_date_formatter_pattern(void *formatter) {
    @autoreleasepool { return ch_text(((__bridge NSDateFormatter *)formatter).dateFormat); }
}

ChText ch_intl_date_format(void *formatter, double secondsSince1970) {
    @autoreleasepool {
        return ch_text([(__bridge NSDateFormatter *)formatter stringFromDate:[CH_CLASS(NSDate) dateWithTimeIntervalSince1970:secondsSince1970]]);
    }
}

ChText ch_intl_date_pattern_from_template(void *locale, const char *templateText) {
    @autoreleasepool {
        return ch_text([CH_CLASS(NSDateFormatter) dateFormatFromTemplate:ch_apple_string(templateText) options:0 locale:(__bridge NSLocale *)locale]);
    }
}

void *ch_intl_relative_formatter_create(void *locale, int32_t usesNames, int32_t unitsStyle) {
    @autoreleasepool {
        NSRelativeDateTimeFormatter *formatter = [[CH_CLASS(NSRelativeDateTimeFormatter) alloc] init];
        formatter.locale = (__bridge NSLocale *)locale;
        formatter.dateTimeStyle = usesNames ? NSRelativeDateTimeFormatterStyleNamed : NSRelativeDateTimeFormatterStyleNumeric;
        switch (unitsStyle) {
        case CH_INTL_UNITS_SHORT: formatter.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleShort; break;
        case CH_INTL_UNITS_ABBREVIATED: formatter.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleAbbreviated; break;
        default: formatter.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleFull; break;
        }
        return (__bridge_retained void *)formatter;
    }
}

ChText ch_intl_relative_format(void *formatter, int32_t unit, int64_t value) {
    @autoreleasepool {
        NSDateComponents *components = [[CH_CLASS(NSDateComponents) alloc] init];
        NSInteger count = (NSInteger)value;
        switch (unit) {
        case CH_INTL_UNIT_YEAR: components.year = count; break;
        case CH_INTL_UNIT_MONTH: components.month = count; break;
        case CH_INTL_UNIT_WEEK: components.weekOfMonth = count; break; // The formatter ignores weekOfYear.
        case CH_INTL_UNIT_DAY: components.day = count; break;
        case CH_INTL_UNIT_HOUR: components.hour = count; break;
        case CH_INTL_UNIT_MINUTE: components.minute = count; break;
        default: components.second = count; break;
        }
        return ch_text([(__bridge NSRelativeDateTimeFormatter *)formatter localizedStringFromDateComponents:components]);
    }
}

// ---- Text ----

int32_t ch_intl_compare(void *locale, const char *a, size_t aLength, const char *b, size_t bLength, int32_t options) {
    @autoreleasepool {
        NSStringCompareOptions flags = 0;
        if (options & CH_INTL_IGNORE_CASE) flags |= NSCaseInsensitiveSearch;
        if (options & CH_INTL_IGNORE_DIACRITICS) flags |= NSDiacriticInsensitiveSearch;
        if (options & CH_INTL_NUMERIC) flags |= NSNumericSearch;
        NSString *left = ch_apple_string_with_length(a, aLength);
        NSString *right = ch_apple_string_with_length(b, bLength);
        return (int32_t)[left compare:right options:flags range:NSMakeRange(0, left.length) locale:(__bridge NSLocale *)locale];
    }
}

void *ch_intl_string_create(const char *text, size_t length, size_t *outUTF16Length) {
    @autoreleasepool {
        NSString *string = ch_apple_string_with_length(text, length);
        *outUTF16Length = string.length;
        return (__bridge_retained void *)string;
    }
}

void ch_intl_segments(void *string, size_t start, size_t count, int32_t kind, void (^visit)(size_t start, size_t count)) {
    @autoreleasepool {
        NSStringEnumerationOptions options = NSStringEnumerationSubstringNotRequired;
        switch (kind) {
        case CH_INTL_WORDS: options |= NSStringEnumerationByWords; break;
        case CH_INTL_SENTENCES: options |= NSStringEnumerationBySentences; break;
        default: options |= NSStringEnumerationByComposedCharacterSequences; break;
        }
        [(__bridge NSString *)string enumerateSubstringsInRange:NSMakeRange(start, count) options:options
                                                     usingBlock:^(NSString *part, NSRange range, NSRange enclosing, BOOL *stop) {
            (void)part; (void)enclosing; (void)stop;
            visit(range.location, range.length);
        }];
    }
}

#endif
