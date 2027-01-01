// @ref LLP 0006#start-without-foundation -- Android Intl, Unicode normalization, and UTS #46 IDNA via public android.icu.* JNI (API 24+)
// @ref LLP 0007#urls -- The URL standard needs the domain names of UTS #46
#if defined(__ANDROID__)

#include "AndroidInternal.h"
#include <ctype.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/system_properties.h>
#include <time.h>

/* ---- Cached JNI IDs for android.icu.* (API 24+, with API 28+ optional enhancements) ---- */

typedef struct ChAndroidIntlIds {
    int ready;
    /* Normalizer2 */
    jclass clsNormalizer2;
    jmethodID mNormNFC, mNormNFD, mNormNFKC, mNormNFKD, mNormalize;
    /* IDNA */
    jclass clsIDNA, clsIDNAInfo;
    jmethodID mIdnaGetUTS46, mIdnaNameToASCII, mIdnaInfoInit, mIdnaInfoGetErrors;
    jint idnaFlags;
    /* java.util.Locale (FORMAT category, matching Hermes and ibex-jsi) */
    jclass clsJavaLocale;
    jmethodID mJavaLocGetDefaultCat, mJavaLocToLanguageTag;
    jobject locCatFormat; /* Cached global ref, intentionally never deleted on exit */
    /* ULocale */
    jclass clsULocale;
    jmethodID mULocGetDefault, mULocGetAvailable, mULocForLanguageTag, mULocInit, mULocToLanguageTag, mULocSetKeywordValue;
    /* TimeZone */
    jclass clsTimeZone;
    jmethodID mTzGetDefault, mTzGetID, mTzGetAvailableIDs, mTzGetTimeZone;
    /* Currency */
    jclass clsCurrency;
    jmethodID mCurrGetAvailable, mCurrGetCode, mCurrGetInstance, mCurrGetSymbol, mCurrGetName;
    /* LocaleDisplayNames + DisplayContext */
    jclass clsLDN, clsDisplayContext;
    jmethodID mLdnGetInstance, mLdnGetInstanceCtx;
    jmethodID mLdnLocale, mLdnLanguage, mLdnRegion, mLdnScript, mLdnKeyValue;
    jobject ctxCapNone;     /* DisplayContext.CAPITALIZATION_NONE (API 24) */
    jobject ctxNoSubstitute; /* DisplayContext.NO_SUBSTITUTE (API 28+, NULL on 24-27) */
    /* UCharacter */
    jclass clsUCharacter;
    jmethodID mToUpper, mToLower;
    /* Calendar */
    jclass clsCalendar;
    jmethodID mCalGetInstanceLoc, mCalGetInstanceTzLoc, mCalGetFirstDayOfWeek, mCalGetMinDays;
    /* DecimalFormatSymbols */
    jclass clsDFS;
    jmethodID mDfsGetInstance;
    jmethodID mDfsDecStr, mDfsGrpStr, mDfsMinusStr, mDfsPlusStr, mDfsPctStr; /* API 28+ */
    jmethodID mDfsDecChar, mDfsGrpChar, mDfsMinusChar, mDfsPlusChar, mDfsPctChar; /* API 24 */
    jmethodID mDfsNaN, mDfsInf;
    /* NumberFormat */
    jclass clsNumberFormat;
    jmethodID mNfGetCurrencyInstance, mNfSetCurrency, mNfFormatLong;
    /* DateFormat / SimpleDateFormat / DateTimePatternGenerator / java.util.Date */
    jclass clsDateFormat, clsSimpleDateFormat, clsDTPG, clsDate;
    jmethodID mDfGetDateTime, mDfGetDate, mDfGetTime, mDfFormat, mDfSetCalendar, mDfSetTimeZone;
    jmethodID mSdfInit, mSdfToPattern;
    jmethodID mDtpgGetInstance, mDtpgGetBestPattern;
    jmethodID mDateInit;
    /* RelativeDateTimeFormatter */
    jclass clsRTF;
    jmethodID mRtfGetInstance, mRtfFormatAbs, mRtfFormatRel;
    jobject rtfStyleLong, rtfStyleShort, rtfStyleNarrow;
    jobject rtfDirLast, rtfDirThis, rtfDirNext, rtfDirPlain;
    jobject rtfAbsYear, rtfAbsMonth, rtfAbsWeek, rtfAbsDay, rtfAbsNow;
    jobject rtfRelYears, rtfRelMonths, rtfRelWeeks, rtfRelDays, rtfRelHours, rtfRelMinutes, rtfRelSeconds;
    /* Collator / RuleBasedCollator */
    jclass clsCollator, clsRuleBasedCollator;
    jmethodID mColGetInstance, mColSetStrength, mColSetDecomposition, mColCompare;
    jmethodID mRbcSetNumeric, mRbcSetCaseLevel;
    /* BreakIterator */
    jclass clsBreakIterator;
    jmethodID mBiGetChar, mBiGetWord, mBiGetSentence, mBiSetText, mBiFirst, mBiNext, mBiGetRuleStatus;
    /* Utility classes (java.lang.StringBuilder, java.util.Set, java.util.Iterator, java.lang.Enum) */
    jclass clsStringBuilder;
    jmethodID mSbInit, mSbToString;
    jmethodID mSetIterator, mIterHasNext, mIterNext, mEnumName;
} ChAndroidIntlIds;

static ChAndroidIntlIds g_intl;
static pthread_mutex_t g_intl_init_mutex = PTHREAD_MUTEX_INITIALIZER;

static jobject ch_get_static_obj(JNIEnv *env, jclass cls, const char *field, const char *sig) {
    if (!cls) return NULL;
    jfieldID fid = (*env)->GetStaticFieldID(env, cls, field, sig);
    if (ch_android_clear_exception(env) || !fid) return NULL;
    jobject local = (*env)->GetStaticObjectField(env, cls, fid);
    if (ch_android_clear_exception(env) || !local) return NULL;
    jobject global = (*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    return global;
}

static jint ch_get_static_int(JNIEnv *env, jclass cls, const char *field, jint fallback) {
    if (!cls) return fallback;
    jfieldID fid = (*env)->GetStaticFieldID(env, cls, field, "I");
    if (ch_android_clear_exception(env) || !fid) return fallback;
    jint val = (*env)->GetStaticIntField(env, cls, fid);
    if (ch_android_clear_exception(env)) return fallback;
    return val;
}

static int ch_android_intl_ensure_ids(JNIEnv *env) {
    if (g_intl.ready) return 1;
    pthread_mutex_lock(&g_intl_init_mutex);
    if (!g_intl.ready) {
        if ((*env)->PushLocalFrame(env, 64) == JNI_OK) {
            /* Normalizer2 */
            g_intl.clsNormalizer2 = ch_android_find_global_class(env, "android/icu/text/Normalizer2");
            if (g_intl.clsNormalizer2) {
                g_intl.mNormNFC = (*env)->GetStaticMethodID(env, g_intl.clsNormalizer2, "getNFCInstance", "()Landroid/icu/text/Normalizer2;");
                g_intl.mNormNFD = (*env)->GetStaticMethodID(env, g_intl.clsNormalizer2, "getNFDInstance", "()Landroid/icu/text/Normalizer2;");
                g_intl.mNormNFKC = (*env)->GetStaticMethodID(env, g_intl.clsNormalizer2, "getNFKCInstance", "()Landroid/icu/text/Normalizer2;");
                g_intl.mNormNFKD = (*env)->GetStaticMethodID(env, g_intl.clsNormalizer2, "getNFKDInstance", "()Landroid/icu/text/Normalizer2;");
                g_intl.mNormalize = (*env)->GetMethodID(env, g_intl.clsNormalizer2, "normalize", "(Ljava/lang/CharSequence;)Ljava/lang/String;");
                ch_android_clear_exception(env);
            }

            /* IDNA */
            g_intl.clsIDNA = ch_android_find_global_class(env, "android/icu/text/IDNA");
            g_intl.clsIDNAInfo = ch_android_find_global_class(env, "android/icu/text/IDNA$Info");
            if (g_intl.clsIDNA && g_intl.clsIDNAInfo) {
                g_intl.mIdnaGetUTS46 = (*env)->GetStaticMethodID(env, g_intl.clsIDNA, "getUTS46Instance", "(I)Landroid/icu/text/IDNA;");
                g_intl.mIdnaNameToASCII = (*env)->GetMethodID(env, g_intl.clsIDNA, "nameToASCII",
                    "(Ljava/lang/CharSequence;Ljava/lang/StringBuilder;Landroid/icu/text/IDNA$Info;)Ljava/lang/StringBuilder;");
                g_intl.mIdnaInfoInit = (*env)->GetMethodID(env, g_intl.clsIDNAInfo, "<init>", "()V");
                g_intl.mIdnaInfoGetErrors = (*env)->GetMethodID(env, g_intl.clsIDNAInfo, "getErrors", "()Ljava/util/Set;");
                g_intl.idnaFlags =
                    ch_get_static_int(env, g_intl.clsIDNA, "CHECK_BIDI", 4) |
                    ch_get_static_int(env, g_intl.clsIDNA, "CHECK_CONTEXTJ", 8) |
                    ch_get_static_int(env, g_intl.clsIDNA, "NONTRANSITIONAL_TO_ASCII", 16) |
                    ch_get_static_int(env, g_intl.clsIDNA, "NONTRANSITIONAL_TO_UNICODE", 32);
                ch_android_clear_exception(env);
            }

            /* java.util.Locale + Locale.Category.FORMAT (API 24+, matches Hermes and ibex-jsi) */
            g_intl.clsJavaLocale = ch_android_find_global_class(env, "java/util/Locale");
            jclass clsLocCat = (*env)->FindClass(env, "java/util/Locale$Category");
            ch_android_clear_exception(env);
            if (g_intl.clsJavaLocale && clsLocCat) {
                g_intl.mJavaLocGetDefaultCat = (*env)->GetStaticMethodID(env, g_intl.clsJavaLocale, "getDefault",
                    "(Ljava/util/Locale$Category;)Ljava/util/Locale;");
                g_intl.mJavaLocToLanguageTag = (*env)->GetMethodID(env, g_intl.clsJavaLocale, "toLanguageTag", "()Ljava/lang/String;");
                g_intl.locCatFormat = ch_get_static_obj(env, clsLocCat, "FORMAT", "Ljava/util/Locale$Category;");
                ch_android_clear_exception(env);
            }

            /* ULocale */
            g_intl.clsULocale = ch_android_find_global_class(env, "android/icu/util/ULocale");
            if (g_intl.clsULocale) {
                g_intl.mULocGetDefault = (*env)->GetStaticMethodID(env, g_intl.clsULocale, "getDefault", "()Landroid/icu/util/ULocale;");
                g_intl.mULocGetAvailable = (*env)->GetStaticMethodID(env, g_intl.clsULocale, "getAvailableLocales", "()[Landroid/icu/util/ULocale;");
                g_intl.mULocForLanguageTag = (*env)->GetStaticMethodID(env, g_intl.clsULocale, "forLanguageTag", "(Ljava/lang/String;)Landroid/icu/util/ULocale;");
                g_intl.mULocInit = (*env)->GetMethodID(env, g_intl.clsULocale, "<init>", "(Ljava/lang/String;)V");
                g_intl.mULocToLanguageTag = (*env)->GetMethodID(env, g_intl.clsULocale, "toLanguageTag", "()Ljava/lang/String;");
                g_intl.mULocSetKeywordValue = (*env)->GetMethodID(env, g_intl.clsULocale, "setKeywordValue",
                    "(Ljava/lang/String;Ljava/lang/String;)Landroid/icu/util/ULocale;");
                ch_android_clear_exception(env);
            }

            /* TimeZone */
            g_intl.clsTimeZone = ch_android_find_global_class(env, "android/icu/util/TimeZone");
            if (g_intl.clsTimeZone) {
                g_intl.mTzGetDefault = (*env)->GetStaticMethodID(env, g_intl.clsTimeZone, "getDefault", "()Landroid/icu/util/TimeZone;");
                g_intl.mTzGetID = (*env)->GetMethodID(env, g_intl.clsTimeZone, "getID", "()Ljava/lang/String;");
                g_intl.mTzGetAvailableIDs = (*env)->GetStaticMethodID(env, g_intl.clsTimeZone, "getAvailableIDs", "()[Ljava/lang/String;");
                g_intl.mTzGetTimeZone = (*env)->GetStaticMethodID(env, g_intl.clsTimeZone, "getTimeZone", "(Ljava/lang/String;)Landroid/icu/util/TimeZone;");
                ch_android_clear_exception(env);
            }

            /* Currency */
            g_intl.clsCurrency = ch_android_find_global_class(env, "android/icu/util/Currency");
            if (g_intl.clsCurrency) {
                g_intl.mCurrGetAvailable = (*env)->GetStaticMethodID(env, g_intl.clsCurrency, "getAvailableCurrencies", "()Ljava/util/Set;");
                g_intl.mCurrGetCode = (*env)->GetMethodID(env, g_intl.clsCurrency, "getCurrencyCode", "()Ljava/lang/String;");
                g_intl.mCurrGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsCurrency, "getInstance", "(Ljava/lang/String;)Landroid/icu/util/Currency;");
                g_intl.mCurrGetSymbol = (*env)->GetMethodID(env, g_intl.clsCurrency, "getSymbol", "(Landroid/icu/util/ULocale;)Ljava/lang/String;");
                g_intl.mCurrGetName = (*env)->GetMethodID(env, g_intl.clsCurrency, "getName", "(Landroid/icu/util/ULocale;I[Z)Ljava/lang/String;");
                ch_android_clear_exception(env);
            }

            /* LocaleDisplayNames + DisplayContext */
            g_intl.clsLDN = ch_android_find_global_class(env, "android/icu/text/LocaleDisplayNames");
            g_intl.clsDisplayContext = ch_android_find_global_class(env, "android/icu/text/DisplayContext");
            if (g_intl.clsLDN) {
                g_intl.mLdnGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsLDN, "getInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/LocaleDisplayNames;");
                g_intl.mLdnGetInstanceCtx = (*env)->GetStaticMethodID(env, g_intl.clsLDN, "getInstance",
                    "(Landroid/icu/util/ULocale;[Landroid/icu/text/DisplayContext;)Landroid/icu/text/LocaleDisplayNames;");
                g_intl.mLdnLocale = (*env)->GetMethodID(env, g_intl.clsLDN, "localeDisplayName", "(Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mLdnLanguage = (*env)->GetMethodID(env, g_intl.clsLDN, "languageDisplayName", "(Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mLdnRegion = (*env)->GetMethodID(env, g_intl.clsLDN, "regionDisplayName", "(Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mLdnScript = (*env)->GetMethodID(env, g_intl.clsLDN, "scriptDisplayName", "(Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mLdnKeyValue = (*env)->GetMethodID(env, g_intl.clsLDN, "keyValueDisplayName",
                    "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
                ch_android_clear_exception(env);
            }
            if (g_intl.clsDisplayContext) {
                g_intl.ctxCapNone = ch_get_static_obj(env, g_intl.clsDisplayContext, "CAPITALIZATION_NONE", "Landroid/icu/text/DisplayContext;");
                g_intl.ctxNoSubstitute = ch_get_static_obj(env, g_intl.clsDisplayContext, "NO_SUBSTITUTE", "Landroid/icu/text/DisplayContext;");
            }

            /* UCharacter */
            g_intl.clsUCharacter = ch_android_find_global_class(env, "android/icu/lang/UCharacter");
            if (g_intl.clsUCharacter) {
                g_intl.mToUpper = (*env)->GetStaticMethodID(env, g_intl.clsUCharacter, "toUpperCase",
                    "(Landroid/icu/util/ULocale;Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mToLower = (*env)->GetStaticMethodID(env, g_intl.clsUCharacter, "toLowerCase",
                    "(Landroid/icu/util/ULocale;Ljava/lang/String;)Ljava/lang/String;");
                ch_android_clear_exception(env);
            }

            /* Calendar */
            g_intl.clsCalendar = ch_android_find_global_class(env, "android/icu/util/Calendar");
            if (g_intl.clsCalendar) {
                g_intl.mCalGetInstanceLoc = (*env)->GetStaticMethodID(env, g_intl.clsCalendar, "getInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/util/Calendar;");
                g_intl.mCalGetInstanceTzLoc = (*env)->GetStaticMethodID(env, g_intl.clsCalendar, "getInstance",
                    "(Landroid/icu/util/TimeZone;Landroid/icu/util/ULocale;)Landroid/icu/util/Calendar;");
                g_intl.mCalGetFirstDayOfWeek = (*env)->GetMethodID(env, g_intl.clsCalendar, "getFirstDayOfWeek", "()I");
                g_intl.mCalGetMinDays = (*env)->GetMethodID(env, g_intl.clsCalendar, "getMinimalDaysInFirstWeek", "()I");
                ch_android_clear_exception(env);
            }

            /* DecimalFormatSymbols */
            g_intl.clsDFS = ch_android_find_global_class(env, "android/icu/text/DecimalFormatSymbols");
            if (g_intl.clsDFS) {
                g_intl.mDfsGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsDFS, "getInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/DecimalFormatSymbols;");
                g_intl.mDfsDecChar = (*env)->GetMethodID(env, g_intl.clsDFS, "getDecimalSeparator", "()C");
                g_intl.mDfsGrpChar = (*env)->GetMethodID(env, g_intl.clsDFS, "getGroupingSeparator", "()C");
                g_intl.mDfsMinusChar = (*env)->GetMethodID(env, g_intl.clsDFS, "getMinusSign", "()C");
                g_intl.mDfsPlusChar = (*env)->GetMethodID(env, g_intl.clsDFS, "getPlusSign", "()C");
                g_intl.mDfsPctChar = (*env)->GetMethodID(env, g_intl.clsDFS, "getPercent", "()C");
                g_intl.mDfsNaN = (*env)->GetMethodID(env, g_intl.clsDFS, "getNaN", "()Ljava/lang/String;");
                g_intl.mDfsInf = (*env)->GetMethodID(env, g_intl.clsDFS, "getInfinity", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
                /* API 28+ multi-char accessors (NULL on API 24-27) */
                g_intl.mDfsDecStr = (*env)->GetMethodID(env, g_intl.clsDFS, "getDecimalSeparatorString", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
                g_intl.mDfsGrpStr = (*env)->GetMethodID(env, g_intl.clsDFS, "getGroupingSeparatorString", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
                g_intl.mDfsMinusStr = (*env)->GetMethodID(env, g_intl.clsDFS, "getMinusSignString", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
                g_intl.mDfsPlusStr = (*env)->GetMethodID(env, g_intl.clsDFS, "getPlusSignString", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
                g_intl.mDfsPctStr = (*env)->GetMethodID(env, g_intl.clsDFS, "getPercentString", "()Ljava/lang/String;");
                ch_android_clear_exception(env);
            }

            /* NumberFormat */
            g_intl.clsNumberFormat = ch_android_find_global_class(env, "android/icu/text/NumberFormat");
            if (g_intl.clsNumberFormat) {
                g_intl.mNfGetCurrencyInstance = (*env)->GetStaticMethodID(env, g_intl.clsNumberFormat, "getCurrencyInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/NumberFormat;");
                g_intl.mNfSetCurrency = (*env)->GetMethodID(env, g_intl.clsNumberFormat, "setCurrency", "(Landroid/icu/util/Currency;)V");
                g_intl.mNfFormatLong = (*env)->GetMethodID(env, g_intl.clsNumberFormat, "format", "(J)Ljava/lang/String;");
                ch_android_clear_exception(env);
            }

            /* DateFormat / SimpleDateFormat / DateTimePatternGenerator / Date */
            g_intl.clsDateFormat = ch_android_find_global_class(env, "android/icu/text/DateFormat");
            g_intl.clsSimpleDateFormat = ch_android_find_global_class(env, "android/icu/text/SimpleDateFormat");
            g_intl.clsDTPG = ch_android_find_global_class(env, "android/icu/text/DateTimePatternGenerator");
            g_intl.clsDate = ch_android_find_global_class(env, "java/util/Date");
            if (g_intl.clsDateFormat && g_intl.clsSimpleDateFormat && g_intl.clsDTPG && g_intl.clsDate) {
                g_intl.mDfGetDateTime = (*env)->GetStaticMethodID(env, g_intl.clsDateFormat, "getDateTimeInstance",
                    "(Landroid/icu/util/Calendar;IILandroid/icu/util/ULocale;)Landroid/icu/text/DateFormat;");
                g_intl.mDfGetDate = (*env)->GetStaticMethodID(env, g_intl.clsDateFormat, "getDateInstance",
                    "(Landroid/icu/util/Calendar;ILandroid/icu/util/ULocale;)Landroid/icu/text/DateFormat;");
                g_intl.mDfGetTime = (*env)->GetStaticMethodID(env, g_intl.clsDateFormat, "getTimeInstance",
                    "(Landroid/icu/util/Calendar;ILandroid/icu/util/ULocale;)Landroid/icu/text/DateFormat;");
                g_intl.mDfFormat = (*env)->GetMethodID(env, g_intl.clsDateFormat, "format", "(Ljava/util/Date;)Ljava/lang/String;");
                g_intl.mDfSetCalendar = (*env)->GetMethodID(env, g_intl.clsDateFormat, "setCalendar", "(Landroid/icu/util/Calendar;)V");
                g_intl.mDfSetTimeZone = (*env)->GetMethodID(env, g_intl.clsDateFormat, "setTimeZone", "(Landroid/icu/util/TimeZone;)V");
                g_intl.mSdfInit = (*env)->GetMethodID(env, g_intl.clsSimpleDateFormat, "<init>",
                    "(Ljava/lang/String;Landroid/icu/util/ULocale;)V");
                g_intl.mSdfToPattern = (*env)->GetMethodID(env, g_intl.clsSimpleDateFormat, "toPattern", "()Ljava/lang/String;");
                g_intl.mDtpgGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsDTPG, "getInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/DateTimePatternGenerator;");
                g_intl.mDtpgGetBestPattern = (*env)->GetMethodID(env, g_intl.clsDTPG, "getBestPattern", "(Ljava/lang/String;)Ljava/lang/String;");
                g_intl.mDateInit = (*env)->GetMethodID(env, g_intl.clsDate, "<init>", "(J)V");
                ch_android_clear_exception(env);
            }

            /* RelativeDateTimeFormatter */
            g_intl.clsRTF = ch_android_find_global_class(env, "android/icu/text/RelativeDateTimeFormatter");
            if (g_intl.clsRTF) {
                g_intl.mRtfGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsRTF, "getInstance",
                    "(Landroid/icu/util/ULocale;Landroid/icu/text/NumberFormat;Landroid/icu/text/RelativeDateTimeFormatter$Style;Landroid/icu/text/DisplayContext;)Landroid/icu/text/RelativeDateTimeFormatter;");
                g_intl.mRtfFormatAbs = (*env)->GetMethodID(env, g_intl.clsRTF, "format",
                    "(Landroid/icu/text/RelativeDateTimeFormatter$Direction;Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;)Ljava/lang/String;");
                g_intl.mRtfFormatRel = (*env)->GetMethodID(env, g_intl.clsRTF, "format",
                    "(DLandroid/icu/text/RelativeDateTimeFormatter$Direction;Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;)Ljava/lang/String;");
                jclass cStyle = (*env)->FindClass(env, "android/icu/text/RelativeDateTimeFormatter$Style");
                jclass cDir = (*env)->FindClass(env, "android/icu/text/RelativeDateTimeFormatter$Direction");
                jclass cAbs = (*env)->FindClass(env, "android/icu/text/RelativeDateTimeFormatter$AbsoluteUnit");
                jclass cRel = (*env)->FindClass(env, "android/icu/text/RelativeDateTimeFormatter$RelativeUnit");
                ch_android_clear_exception(env);
                g_intl.rtfStyleLong = ch_get_static_obj(env, cStyle, "LONG", "Landroid/icu/text/RelativeDateTimeFormatter$Style;");
                g_intl.rtfStyleShort = ch_get_static_obj(env, cStyle, "SHORT", "Landroid/icu/text/RelativeDateTimeFormatter$Style;");
                g_intl.rtfStyleNarrow = ch_get_static_obj(env, cStyle, "NARROW", "Landroid/icu/text/RelativeDateTimeFormatter$Style;");
                g_intl.rtfDirLast = ch_get_static_obj(env, cDir, "LAST", "Landroid/icu/text/RelativeDateTimeFormatter$Direction;");
                g_intl.rtfDirThis = ch_get_static_obj(env, cDir, "THIS", "Landroid/icu/text/RelativeDateTimeFormatter$Direction;");
                g_intl.rtfDirNext = ch_get_static_obj(env, cDir, "NEXT", "Landroid/icu/text/RelativeDateTimeFormatter$Direction;");
                g_intl.rtfDirPlain = ch_get_static_obj(env, cDir, "PLAIN", "Landroid/icu/text/RelativeDateTimeFormatter$Direction;");
                g_intl.rtfAbsYear = ch_get_static_obj(env, cAbs, "YEAR", "Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;");
                g_intl.rtfAbsMonth = ch_get_static_obj(env, cAbs, "MONTH", "Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;");
                g_intl.rtfAbsWeek = ch_get_static_obj(env, cAbs, "WEEK", "Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;");
                g_intl.rtfAbsDay = ch_get_static_obj(env, cAbs, "DAY", "Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;");
                g_intl.rtfAbsNow = ch_get_static_obj(env, cAbs, "NOW", "Landroid/icu/text/RelativeDateTimeFormatter$AbsoluteUnit;");
                g_intl.rtfRelYears = ch_get_static_obj(env, cRel, "YEARS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelMonths = ch_get_static_obj(env, cRel, "MONTHS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelWeeks = ch_get_static_obj(env, cRel, "WEEKS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelDays = ch_get_static_obj(env, cRel, "DAYS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelHours = ch_get_static_obj(env, cRel, "HOURS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelMinutes = ch_get_static_obj(env, cRel, "MINUTES", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
                g_intl.rtfRelSeconds = ch_get_static_obj(env, cRel, "SECONDS", "Landroid/icu/text/RelativeDateTimeFormatter$RelativeUnit;");
            }

            /* Collator / RuleBasedCollator */
            g_intl.clsCollator = ch_android_find_global_class(env, "android/icu/text/Collator");
            g_intl.clsRuleBasedCollator = ch_android_find_global_class(env, "android/icu/text/RuleBasedCollator");
            if (g_intl.clsCollator) {
                g_intl.mColGetInstance = (*env)->GetStaticMethodID(env, g_intl.clsCollator, "getInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/Collator;");
                g_intl.mColSetStrength = (*env)->GetMethodID(env, g_intl.clsCollator, "setStrength", "(I)V");
                g_intl.mColSetDecomposition = (*env)->GetMethodID(env, g_intl.clsCollator, "setDecomposition", "(I)V");
                g_intl.mColCompare = (*env)->GetMethodID(env, g_intl.clsCollator, "compare", "(Ljava/lang/String;Ljava/lang/String;)I");
                ch_android_clear_exception(env);
            }
            if (g_intl.clsRuleBasedCollator) {
                g_intl.mRbcSetNumeric = (*env)->GetMethodID(env, g_intl.clsRuleBasedCollator, "setNumericCollation", "(Z)V");
                g_intl.mRbcSetCaseLevel = (*env)->GetMethodID(env, g_intl.clsRuleBasedCollator, "setCaseLevel", "(Z)V");
                ch_android_clear_exception(env);
            }

            /* BreakIterator */
            g_intl.clsBreakIterator = ch_android_find_global_class(env, "android/icu/text/BreakIterator");
            if (g_intl.clsBreakIterator) {
                g_intl.mBiGetChar = (*env)->GetStaticMethodID(env, g_intl.clsBreakIterator, "getCharacterInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/BreakIterator;");
                g_intl.mBiGetWord = (*env)->GetStaticMethodID(env, g_intl.clsBreakIterator, "getWordInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/BreakIterator;");
                g_intl.mBiGetSentence = (*env)->GetStaticMethodID(env, g_intl.clsBreakIterator, "getSentenceInstance",
                    "(Landroid/icu/util/ULocale;)Landroid/icu/text/BreakIterator;");
                g_intl.mBiSetText = (*env)->GetMethodID(env, g_intl.clsBreakIterator, "setText", "(Ljava/lang/String;)V");
                g_intl.mBiFirst = (*env)->GetMethodID(env, g_intl.clsBreakIterator, "first", "()I");
                g_intl.mBiNext = (*env)->GetMethodID(env, g_intl.clsBreakIterator, "next", "()I");
                g_intl.mBiGetRuleStatus = (*env)->GetMethodID(env, g_intl.clsBreakIterator, "getRuleStatus", "()I");
                ch_android_clear_exception(env);
            }

            /* Utility classes */
            g_intl.clsStringBuilder = ch_android_find_global_class(env, "java/lang/StringBuilder");
            jclass clsSet = (*env)->FindClass(env, "java/util/Set");
            jclass clsIter = (*env)->FindClass(env, "java/util/Iterator");
            jclass clsEnum = (*env)->FindClass(env, "java/lang/Enum");
            if (g_intl.clsStringBuilder) {
                g_intl.mSbInit = (*env)->GetMethodID(env, g_intl.clsStringBuilder, "<init>", "()V");
                g_intl.mSbToString = (*env)->GetMethodID(env, g_intl.clsStringBuilder, "toString", "()Ljava/lang/String;");
            }
            if (clsSet) g_intl.mSetIterator = (*env)->GetMethodID(env, clsSet, "iterator", "()Ljava/util/Iterator;");
            if (clsIter) {
                g_intl.mIterHasNext = (*env)->GetMethodID(env, clsIter, "hasNext", "()Z");
                g_intl.mIterNext = (*env)->GetMethodID(env, clsIter, "next", "()Ljava/lang/Object;");
            }
            if (clsEnum) g_intl.mEnumName = (*env)->GetMethodID(env, clsEnum, "name", "()Ljava/lang/String;");
            ch_android_clear_exception(env);

            if (g_intl.clsULocale && g_intl.clsTimeZone && g_intl.clsDateFormat && g_intl.clsSimpleDateFormat) {
                g_intl.ready = 1;
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    int ok = g_intl.ready;
    pthread_mutex_unlock(&g_intl_init_mutex);
    return ok;
}

/* ---- Helpers ---- */

static const char *ch_android_icu_calendar_keyword(const char *name) {
    if (name == NULL || name[0] == '\0') return "gregorian";
    if (strcmp(name, "gregory") == 0 || strcmp(name, "gregorian") == 0) return "gregorian";
    if (strcmp(name, "ethioaa") == 0) return "ethiopic-amete-alem";
    if (strcmp(name, "islamicc") == 0) return "islamic-civil";
    if (strcmp(name, "buddhist") == 0 || strcmp(name, "chinese") == 0 || strcmp(name, "coptic") == 0 ||
        strcmp(name, "ethiopic") == 0 || strcmp(name, "hebrew") == 0 || strcmp(name, "indian") == 0 ||
        strcmp(name, "islamic") == 0 || strcmp(name, "islamic-civil") == 0 || strcmp(name, "islamic-tbla") == 0 ||
        strcmp(name, "islamic-umalqura") == 0 || strcmp(name, "iso8601") == 0 || strcmp(name, "japanese") == 0 ||
        strcmp(name, "persian") == 0 || strcmp(name, "roc") == 0) {
        return name;
    }
    return NULL;
}

static jint ch_android_date_style(int32_t style) {
    switch (style) {
    case CH_ANDROID_INTL_STYLE_FULL: return 0;   /* DateFormat.FULL */
    case CH_ANDROID_INTL_STYLE_LONG: return 1;   /* DateFormat.LONG */
    case CH_ANDROID_INTL_STYLE_MEDIUM: return 2; /* DateFormat.MEDIUM */
    case CH_ANDROID_INTL_STYLE_SHORT: return 3;  /* DateFormat.SHORT */
    default: return -1;                          /* DateFormat.NONE */
    }
}

/* ---- Opaque handles ---- */

typedef struct ChAndroidLocale {
    ChAndroidObject base;
    jobject ulocale;     /* Global ref to android.icu.util.ULocale (or NULL in no-JVM mode) */
    jobject ldn;         /* Lazily created global ref to LocaleDisplayNames */
    jobject collators[8]; /* Lazily cached Collator per 3-bit options mask (single-VM owned) */
    char *tag;           /* Copy of locale identifier for no-JVM fallback */
} ChAndroidLocale;

static void ch_android_locale_destroy(void *obj) {
    ChAndroidLocale *loc = (ChAndroidLocale *)obj;
    int hasRefs = (loc->ulocale != NULL || loc->ldn != NULL);
    for (int i = 0; i < 8 && !hasRefs; i++) {
        if (loc->collators[i] != NULL) hasRefs = 1;
    }
    JNIEnv *env = hasRefs ? ch_android_jni_env() : NULL;
    if (env != NULL) {
        if (loc->ulocale) (*env)->DeleteGlobalRef(env, loc->ulocale);
        if (loc->ldn) (*env)->DeleteGlobalRef(env, loc->ldn);
        for (int i = 0; i < 8; i++) {
            if (loc->collators[i]) (*env)->DeleteGlobalRef(env, loc->collators[i]);
        }
    }
    free(loc->tag);
    free(loc);
}

static jobject ch_android_locale_get_ulocale(JNIEnv *env, ChAndroidLocale *loc) {
    if (loc == NULL) return NULL;
    if (loc->ulocale != NULL) return loc->ulocale;
    /* Lazily upgrade a no-JVM handle if JVM became available later. */
    if (loc->tag != NULL && g_intl.mULocForLanguageTag) {
        size_t len = strlen(loc->tag);
        char *bcp = (char *)malloc(len + 1);
        if (!bcp) abort();
        for (size_t i = 0; i <= len; i++) bcp[i] = (loc->tag[i] == '_') ? '-' : loc->tag[i];
        jstring jtag = ch_android_jstring_from_cstr(env, bcp);
        free(bcp);
        jobject uloc = jtag ? (*env)->CallStaticObjectMethod(env, g_intl.clsULocale, g_intl.mULocForLanguageTag, jtag) : NULL;
        if (!ch_android_clear_exception(env) && uloc != NULL) {
            loc->ulocale = (*env)->NewGlobalRef(env, uloc);
        }
    }
    return loc->ulocale;
}

static jobject ch_android_locale_get_ldn(JNIEnv *env, ChAndroidLocale *loc) {
    if (loc->ldn != NULL) return loc->ldn;
    jobject uloc = ch_android_locale_get_ulocale(env, loc);
    if (!uloc || !g_intl.clsLDN) return NULL;
    jobject ldn = NULL;
    if (g_intl.ctxNoSubstitute && g_intl.mLdnGetInstanceCtx && g_intl.clsDisplayContext) {
        jobjectArray arr = (*env)->NewObjectArray(env, 1, g_intl.clsDisplayContext, g_intl.ctxNoSubstitute);
        if (!ch_android_clear_exception(env) && arr != NULL) {
            ldn = (*env)->CallStaticObjectMethod(env, g_intl.clsLDN, g_intl.mLdnGetInstanceCtx, uloc, arr);
            ch_android_clear_exception(env);
        }
    }
    if (ldn == NULL && g_intl.mLdnGetInstance) {
        ldn = (*env)->CallStaticObjectMethod(env, g_intl.clsLDN, g_intl.mLdnGetInstance, uloc);
        ch_android_clear_exception(env);
    }
    if (ldn != NULL) {
        loc->ldn = (*env)->NewGlobalRef(env, ldn);
    }
    return loc->ldn;
}

typedef struct ChAndroidDateFormatter {
    ChAndroidObject base;
    jobject formatter; /* Global ref to android.icu.text.DateFormat */
    jobject locale;    /* Global ref to ULocale (with calendar keyword) */
    jobject timeZone;  /* Global ref to TimeZone */
    int32_t hasOffset;
    int32_t offsetSeconds;
    char *patternFallback;
} ChAndroidDateFormatter;

static void ch_android_df_destroy(void *obj) {
    ChAndroidDateFormatter *df = (ChAndroidDateFormatter *)obj;
    JNIEnv *env = (df->formatter || df->locale || df->timeZone) ? ch_android_jni_env() : NULL;
    if (env != NULL) {
        if (df->formatter) (*env)->DeleteGlobalRef(env, df->formatter);
        if (df->locale) (*env)->DeleteGlobalRef(env, df->locale);
        if (df->timeZone) (*env)->DeleteGlobalRef(env, df->timeZone);
    }
    free(df->patternFallback);
    free(df);
}

typedef struct ChAndroidRelFormatter {
    ChAndroidObject base;
    jobject formatter; /* Global ref to RelativeDateTimeFormatter */
    int32_t usesNames;
    int32_t unitsStyle;
} ChAndroidRelFormatter;

static void ch_android_rtf_destroy(void *obj) {
    ChAndroidRelFormatter *rtf = (ChAndroidRelFormatter *)obj;
    if (rtf->formatter) {
        JNIEnv *env = ch_android_jni_env();
        if (env != NULL) (*env)->DeleteGlobalRef(env, rtf->formatter);
    }
    free(rtf);
}

typedef struct ChAndroidString {
    ChAndroidObject base;
    uint16_t *units;
    size_t count;
} ChAndroidString;

static void ch_android_string_destroy(void *obj) {
    ChAndroidString *s = (ChAndroidString *)obj;
    free(s->units);
    free(s);
}

/* ---- Normalization ---- */

ChAndroidText ch_android_normalize(const char *text, size_t length, int32_t form) {
    if (text == NULL || length == 0) return ch_android_text_dup("", 0);
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsNormalizer2 && g_intl.mNormalize) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            jmethodID getter = g_intl.mNormNFC;
            switch (form) {
            case CH_ANDROID_NORMALIZE_NFD: getter = g_intl.mNormNFD; break;
            case CH_ANDROID_NORMALIZE_NFKC: getter = g_intl.mNormNFKC; break;
            case CH_ANDROID_NORMALIZE_NFKD: getter = g_intl.mNormNFKD; break;
            default: break;
            }
            jobject norm = (*env)->CallStaticObjectMethod(env, g_intl.clsNormalizer2, getter);
            jstring src = !ch_android_clear_exception(env) && norm ? ch_android_jstring_from_utf8(env, text, length) : NULL;
            jstring out = src ? (jstring)(*env)->CallObjectMethod(env, norm, g_intl.mNormalize, src) : NULL;
            ChAndroidText res = { NULL, 0 };
            if (!ch_android_clear_exception(env) && out != NULL) {
                res = ch_android_text_from_jstring(env, out);
            }
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes != NULL) return res;
        }
    }
    /* No-JVM fallback via NDK public libicu.so (API 31+) */
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && icu->unorm2_normalize && icu->unorm2_getNFCInstance) {
        int32_t err = 0;
        const void *norm = NULL;
        switch (form) {
        case CH_ANDROID_NORMALIZE_NFD: norm = icu->unorm2_getNFDInstance(&err); break;
        case CH_ANDROID_NORMALIZE_NFKC: norm = icu->unorm2_getNFKCInstance(&err); break;
        case CH_ANDROID_NORMALIZE_NFKD: norm = icu->unorm2_getNFKDInstance(&err); break;
        default: norm = icu->unorm2_getNFCInstance(&err); break;
        }
        if (err <= 0 && norm != NULL) {
            size_t u16Len = 0;
            uint16_t *u16 = ch_android_utf8_to_utf16(text, length, &u16Len);
            int32_t cap = (int32_t)(u16Len * 2 + 16);
            uint16_t *dest = (uint16_t *)malloc((size_t)cap * sizeof(uint16_t));
            if (!dest) abort();
            err = 0;
            int32_t needed = icu->unorm2_normalize(norm, u16, (int32_t)u16Len, dest, cap, &err);
            if (err == 15 /* U_BUFFER_OVERFLOW_ERROR */ && needed > 0) {
                free(dest);
                cap = needed + 1;
                dest = (uint16_t *)malloc((size_t)cap * sizeof(uint16_t));
                if (!dest) abort();
                err = 0;
                needed = icu->unorm2_normalize(norm, u16, (int32_t)u16Len, dest, cap, &err);
            }
            free(u16);
            if (err <= 0 && needed >= 0) {
                ChAndroidText res = ch_android_text_from_utf16(dest, (size_t)needed);
                free(dest);
                return res;
            }
            free(dest);
        }
    }
    return ch_android_text_dup(text, length);
}

/* ---- UTS #46 Domain to ASCII (IDNA) ---- */

static int ch_android_idna_error_ignored(const char *name) {
    return strcmp(name, "EMPTY_LABEL") == 0 ||
           strcmp(name, "LABEL_TOO_LONG") == 0 ||
           strcmp(name, "DOMAIN_NAME_TOO_LONG") == 0 ||
           strcmp(name, "LEADING_HYPHEN") == 0 ||
           strcmp(name, "TRAILING_HYPHEN") == 0 ||
           strcmp(name, "HYPHEN_3_4") == 0;
}

size_t ch_android_domain_to_ascii(const char *domain, size_t length, char *out, size_t capacity, int32_t *outErrors) {
    *outErrors = -1;
    if (domain == NULL || length == 0) return 0;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsIDNA && g_intl.mIdnaGetUTS46 && g_intl.mIdnaNameToASCII) {
        if ((*env)->PushLocalFrame(env, 32) == JNI_OK) {
            size_t resultLen = 0;
            jobject idna = (*env)->CallStaticObjectMethod(env, g_intl.clsIDNA, g_intl.mIdnaGetUTS46, g_intl.idnaFlags);
            jobject info = !ch_android_clear_exception(env) && idna ? (*env)->NewObject(env, g_intl.clsIDNAInfo, g_intl.mIdnaInfoInit) : NULL;
            jobject sb = !ch_android_clear_exception(env) && info ? (*env)->NewObject(env, g_intl.clsStringBuilder, g_intl.mSbInit) : NULL;
            jstring jdom = !ch_android_clear_exception(env) && sb ? ch_android_jstring_from_utf8(env, domain, length) : NULL;
            if (jdom != NULL) {
                (*env)->CallObjectMethod(env, idna, g_intl.mIdnaNameToASCII, jdom, sb, info);
                if (!ch_android_clear_exception(env)) {
                    int32_t fatalErrors = 0;
                    jobject errSet = (*env)->CallObjectMethod(env, info, g_intl.mIdnaInfoGetErrors);
                    if (!ch_android_clear_exception(env) && errSet != NULL && g_intl.mSetIterator && g_intl.mIterHasNext && g_intl.mIterNext && g_intl.mEnumName) {
                        jobject it = (*env)->CallObjectMethod(env, errSet, g_intl.mSetIterator);
                        if (!ch_android_clear_exception(env) && it != NULL) {
                            while ((*env)->CallBooleanMethod(env, it, g_intl.mIterHasNext)) {
                                jobject errObj = (*env)->CallObjectMethod(env, it, g_intl.mIterNext);
                                if (ch_android_clear_exception(env) || !errObj) break;
                                jstring ename = (jstring)(*env)->CallObjectMethod(env, errObj, g_intl.mEnumName);
                                if (!ch_android_clear_exception(env) && ename) {
                                    ChAndroidText t = ch_android_text_from_jstring(env, ename);
                                    if (t.bytes && !ch_android_idna_error_ignored(t.bytes)) fatalErrors = 1;
                                    free(t.bytes);
                                }
                                (*env)->DeleteLocalRef(env, ename);
                                (*env)->DeleteLocalRef(env, errObj);
                            }
                            ch_android_clear_exception(env);
                        }
                    }
                    jstring asciiStr = (jstring)(*env)->CallObjectMethod(env, sb, g_intl.mSbToString);
                    if (!ch_android_clear_exception(env) && asciiStr != NULL) {
                        ChAndroidText t = ch_android_text_from_jstring(env, asciiStr);
                        if (t.bytes != NULL) {
                            *outErrors = fatalErrors;
                            resultLen = t.length;
                            if (out != NULL && capacity > 0 && t.length > 0) {
                                size_t n = t.length < capacity ? t.length : capacity;
                                memcpy(out, t.bytes, n);
                            }
                            free(t.bytes);
                        }
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            return resultLen;
        }
    }
    /* No-JVM fallback: accept ASCII lowercase only. */
    for (size_t i = 0; i < length; i++) {
        if ((unsigned char)domain[i] >= 0x80) return 0;
    }
    *outErrors = 0;
    if (out != NULL && capacity > 0) {
        size_t n = length < capacity ? length : capacity;
        for (size_t i = 0; i < n; i++) out[i] = (char)tolower((unsigned char)domain[i]);
    }
    return length;
}

/* ---- Locales, TimeZones, Currencies ---- */

ChAndroidText ch_android_intl_current_locale(void) {
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env)) {
        if ((*env)->PushLocalFrame(env, 8) == JNI_OK) {
            ChAndroidText res = { NULL, 0 };
            /* Prefer Locale.getDefault(Locale.Category.FORMAT), matching Hermes and ibex-jsi. */
            if (g_intl.clsJavaLocale && g_intl.mJavaLocGetDefaultCat && g_intl.mJavaLocToLanguageTag && g_intl.locCatFormat) {
                jobject def = (*env)->CallStaticObjectMethod(env, g_intl.clsJavaLocale, g_intl.mJavaLocGetDefaultCat, g_intl.locCatFormat);
                jstring tag = (!ch_android_clear_exception(env) && def)
                    ? (jstring)(*env)->CallObjectMethod(env, def, g_intl.mJavaLocToLanguageTag) : NULL;
                if (!ch_android_clear_exception(env) && tag) res = ch_android_text_from_jstring(env, tag);
            }
            if ((res.bytes == NULL || res.length == 0) && g_intl.mULocGetDefault && g_intl.mULocToLanguageTag) {
                free(res.bytes);
                res.bytes = NULL;
                res.length = 0;
                jobject def = (*env)->CallStaticObjectMethod(env, g_intl.clsULocale, g_intl.mULocGetDefault);
                jstring tag = (!ch_android_clear_exception(env) && def)
                    ? (jstring)(*env)->CallObjectMethod(env, def, g_intl.mULocToLanguageTag) : NULL;
                if (!ch_android_clear_exception(env) && tag) res = ch_android_text_from_jstring(env, tag);
            }
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes && res.length > 0) return res;
            free(res.bytes);
        }
    }
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && icu->uloc_getDefault) {
        const char *d = icu->uloc_getDefault();
        if (d && d[0]) return ch_android_text_dup(d, strlen(d));
    }
    const char *lang = getenv("LC_ALL");
    if (!lang || !lang[0]) lang = getenv("LANG");
    if (lang && lang[0]) {
        const char *dot = strchr(lang, '.');
        size_t n = dot ? (size_t)(dot - lang) : strlen(lang);
        if (n > 0 && !(n == 1 && lang[0] == 'C') && strncmp(lang, "POSIX", n) != 0) {
            return ch_android_text_dup(lang, n);
        }
    }
    return ch_android_text_dup("en-US", 5);
}

ChAndroidText ch_android_intl_current_time_zone(void) {
    const char *tzEnv = getenv("TZ");
    if (tzEnv && tzEnv[0]) {
        if (tzEnv[0] == ':') tzEnv++;
        if (tzEnv[0]) return ch_android_text_dup(tzEnv, strlen(tzEnv));
    }
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.mTzGetDefault && g_intl.mTzGetID) {
        if ((*env)->PushLocalFrame(env, 8) == JNI_OK) {
            jobject tz = (*env)->CallStaticObjectMethod(env, g_intl.clsTimeZone, g_intl.mTzGetDefault);
            jstring id = (!ch_android_clear_exception(env) && tz)
                ? (jstring)(*env)->CallObjectMethod(env, tz, g_intl.mTzGetID) : NULL;
            ChAndroidText res = { NULL, 0 };
            if (!ch_android_clear_exception(env) && id) res = ch_android_text_from_jstring(env, id);
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes && res.length > 0) return res;
            free(res.bytes);
        }
    }
    /* Read Android's system timezone property directly (works even without a JVM, as in ibex-jsi). */
    char propBuf[PROP_VALUE_MAX];
    int propLen = __system_property_get("persist.sys.timezone", propBuf);
    if (propLen > 0) {
        return ch_android_text_dup(propBuf, (size_t)propLen);
    }
    return ch_android_text_dup("UTC", 3);
}

void ch_android_intl_list(int32_t list, ChAndroidTextVisitor visit, void *context) {
    if (visit == NULL) return;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env)) {
        if ((*env)->PushLocalFrame(env, 32) == JNI_OK) {
            int handled = 0;
            if (list == CH_ANDROID_INTL_LIST_LOCALES && g_intl.mULocGetAvailable && g_intl.mULocToLanguageTag) {
                jobjectArray arr = (jobjectArray)(*env)->CallStaticObjectMethod(env, g_intl.clsULocale, g_intl.mULocGetAvailable);
                if (!ch_android_clear_exception(env) && arr != NULL) {
                    jsize n = (*env)->GetArrayLength(env, arr);
                    for (jsize i = 0; i < n; i++) {
                        jobject loc = (*env)->GetObjectArrayElement(env, arr, i);
                        if (loc) {
                            jstring tag = (jstring)(*env)->CallObjectMethod(env, loc, g_intl.mULocToLanguageTag);
                            if (!ch_android_clear_exception(env) && tag) {
                                ChAndroidText t = ch_android_text_from_jstring(env, tag);
                                if (t.bytes && t.length > 0) visit(t.bytes, t.length, context);
                                free(t.bytes);
                                (*env)->DeleteLocalRef(env, tag);
                            }
                            (*env)->DeleteLocalRef(env, loc);
                        }
                    }
                    handled = 1;
                }
            } else if (list == CH_ANDROID_INTL_LIST_TIME_ZONES && g_intl.mTzGetAvailableIDs) {
                jobjectArray arr = (jobjectArray)(*env)->CallStaticObjectMethod(env, g_intl.clsTimeZone, g_intl.mTzGetAvailableIDs);
                if (!ch_android_clear_exception(env) && arr != NULL) {
                    jsize n = (*env)->GetArrayLength(env, arr);
                    for (jsize i = 0; i < n; i++) {
                        jstring id = (jstring)(*env)->GetObjectArrayElement(env, arr, i);
                        if (id) {
                            ChAndroidText t = ch_android_text_from_jstring(env, id);
                            if (t.bytes && t.length > 0) visit(t.bytes, t.length, context);
                            free(t.bytes);
                            (*env)->DeleteLocalRef(env, id);
                        }
                    }
                    handled = 1;
                }
            } else if (list == CH_ANDROID_INTL_LIST_CURRENCIES && g_intl.mCurrGetAvailable && g_intl.mCurrGetCode &&
                       g_intl.mSetIterator && g_intl.mIterHasNext && g_intl.mIterNext) {
                jobject set = (*env)->CallStaticObjectMethod(env, g_intl.clsCurrency, g_intl.mCurrGetAvailable);
                if (!ch_android_clear_exception(env) && set != NULL) {
                    jobject it = (*env)->CallObjectMethod(env, set, g_intl.mSetIterator);
                    if (!ch_android_clear_exception(env) && it != NULL) {
                        while ((*env)->CallBooleanMethod(env, it, g_intl.mIterHasNext)) {
                            jobject cur = (*env)->CallObjectMethod(env, it, g_intl.mIterNext);
                            if (ch_android_clear_exception(env) || !cur) break;
                            jstring code = (jstring)(*env)->CallObjectMethod(env, cur, g_intl.mCurrGetCode);
                            if (!ch_android_clear_exception(env) && code) {
                                ChAndroidText t = ch_android_text_from_jstring(env, code);
                                if (t.bytes && t.length > 0) visit(t.bytes, t.length, context);
                                free(t.bytes);
                                (*env)->DeleteLocalRef(env, code);
                            }
                            (*env)->DeleteLocalRef(env, cur);
                        }
                        ch_android_clear_exception(env);
                        handled = 1;
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            if (handled) return;
        }
    }
    /* No-JVM fallbacks */
    if (list == CH_ANDROID_INTL_LIST_LOCALES) {
        const ChAndroidLibIcu *icu = ch_android_libicu();
        if (icu && icu->uloc_countAvailable && icu->uloc_getAvailable) {
            int32_t n = icu->uloc_countAvailable();
            for (int32_t i = 0; i < n; i++) {
                const char *id = icu->uloc_getAvailable(i);
                if (id && id[0]) visit(id, strlen(id), context);
            }
            return;
        }
        visit("en-US", 5, context);
    } else if (list == CH_ANDROID_INTL_LIST_TIME_ZONES) {
        /* Read Android's tzdata index table directly (same path order as bionic and ibex-jsi). */
        static const char *const tzPaths[] = {
            "/data/misc/zoneinfo/current/tzdata",
            "/apex/com.android.tzdata/etc/tz/tzdata",
            "/system/usr/share/zoneinfo/tzdata",
        };
        int foundAny = 0;
        for (size_t p = 0; p < sizeof(tzPaths) / sizeof(tzPaths[0]); p++) {
            FILE *fp = fopen(tzPaths[p], "rb");
            if (!fp) continue;
            uint8_t hdr[24];
            if (fread(hdr, 1, sizeof(hdr), fp) == sizeof(hdr) && memcmp(hdr, "tzdata", 6) == 0) {
                uint32_t idxOff = ((uint32_t)hdr[12] << 24) | ((uint32_t)hdr[13] << 16) | ((uint32_t)hdr[14] << 8) | hdr[15];
                uint32_t dataOff = ((uint32_t)hdr[16] << 24) | ((uint32_t)hdr[17] << 16) | ((uint32_t)hdr[18] << 8) | hdr[19];
                if (dataOff > idxOff && (dataOff - idxOff) % 52 == 0 && fseek(fp, (long)idxOff, SEEK_SET) == 0) {
                    uint32_t count = (dataOff - idxOff) / 52;
                    uint8_t entry[52];
                    for (uint32_t i = 0; i < count; i++) {
                        if (fread(entry, 1, sizeof(entry), fp) != sizeof(entry)) break;
                        size_t nameLen = 0;
                        while (nameLen < 40 && entry[nameLen] != 0) nameLen++;
                        if (nameLen > 0) {
                            visit((const char *)entry, nameLen, context);
                            foundAny = 1;
                        }
                    }
                }
            }
            fclose(fp);
            if (foundAny) break;
        }
        if (!foundAny) visit("UTC", 3, context);
    } else if (list == CH_ANDROID_INTL_LIST_CURRENCIES) {
        static const char *const common[] = { "USD", "EUR", "GBP", "JPY", "CNY", "CAD", "AUD", "CHF", "PLN", "INR", "BRL", "KRW" };
        for (size_t i = 0; i < sizeof(common) / sizeof(common[0]); i++) {
            visit(common[i], 3, context);
        }
    }
}

void *ch_android_intl_locale_create(const char *identifier) {
    ChAndroidLocale *loc = (ChAndroidLocale *)calloc(1, sizeof(ChAndroidLocale));
    if (!loc) abort();
    loc->base.destroy = ch_android_locale_destroy;
    const char *id = (identifier && identifier[0]) ? identifier : "en-US";
    loc->tag = strdup(id);
    if (!loc->tag) abort();

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env)) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            (void)ch_android_locale_get_ulocale(env, loc);
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    return loc;
}

ChAndroidText ch_android_intl_display_name(void *localePtr, int32_t kind, const char *code) {
    ChAndroidText empty = { NULL, 0 };
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    if (!loc || !code || !code[0]) return empty;

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env)) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            ChAndroidText res = { NULL, 0 };
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            if (uloc != NULL) {
                if (kind == CH_ANDROID_INTL_NAME_CURRENCY) {
                    if (g_intl.clsCurrency && g_intl.mCurrGetInstance && g_intl.mCurrGetName) {
                        jstring jcode = ch_android_jstring_from_cstr(env, code);
                        jobject cur = jcode ? (*env)->CallStaticObjectMethod(env, g_intl.clsCurrency, g_intl.mCurrGetInstance, jcode) : NULL;
                        if (!ch_android_clear_exception(env) && cur != NULL) {
                            /* Currency.LONG_NAME == 1 */
                            jstring name = (jstring)(*env)->CallObjectMethod(env, cur, g_intl.mCurrGetName, uloc, (jint)1, NULL);
                            if (!ch_android_clear_exception(env) && name != NULL) {
                                ChAndroidText t = ch_android_text_from_jstring(env, name);
                                if (t.bytes && strcmp(t.bytes, code) != 0) {
                                    res = t;
                                } else {
                                    free(t.bytes);
                                }
                            }
                        }
                    }
                } else if (kind == CH_ANDROID_INTL_NAME_CALENDAR) {
                    const char *icuCal = ch_android_icu_calendar_keyword(code);
                    jobject ldn = icuCal ? ch_android_locale_get_ldn(env, loc) : NULL;
                    if (ldn && g_intl.mLdnKeyValue) {
                        jstring jkey = ch_android_jstring_from_cstr(env, "calendar");
                        jstring jval = ch_android_jstring_from_cstr(env, icuCal);
                        jstring name = (jkey && jval) ? (jstring)(*env)->CallObjectMethod(env, ldn, g_intl.mLdnKeyValue, jkey, jval) : NULL;
                        if (!ch_android_clear_exception(env) && name != NULL) {
                            ChAndroidText t = ch_android_text_from_jstring(env, name);
                            if (t.bytes && strcmp(t.bytes, icuCal) != 0) {
                                res = t;
                            } else {
                                free(t.bytes);
                            }
                        }
                    }
                } else {
                    jobject ldn = ch_android_locale_get_ldn(env, loc);
                    if (ldn) {
                        jmethodID m = NULL;
                        switch (kind) {
                        case CH_ANDROID_INTL_NAME_LOCALE: m = g_intl.mLdnLocale; break;
                        case CH_ANDROID_INTL_NAME_LANGUAGE: m = g_intl.mLdnLanguage; break;
                        case CH_ANDROID_INTL_NAME_REGION: m = g_intl.mLdnRegion; break;
                        case CH_ANDROID_INTL_NAME_SCRIPT: m = g_intl.mLdnScript; break;
                        default: break;
                        }
                        if (m) {
                            jstring jcode = ch_android_jstring_from_cstr(env, code);
                            jstring name = jcode ? (jstring)(*env)->CallObjectMethod(env, ldn, m, jcode) : NULL;
                            if (!ch_android_clear_exception(env) && name != NULL) {
                                ChAndroidText t = ch_android_text_from_jstring(env, name);
                                /* On API 24-27 without NO_SUBSTITUTE, ICU echoes unknown codes verbatim. */
                                if (g_intl.ctxNoSubstitute != NULL || (t.bytes && strcmp(t.bytes, code) != 0)) {
                                    res = t;
                                } else {
                                    free(t.bytes);
                                }
                            }
                        }
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            return res;
        }
    }

    /* No-JVM fallback via NDK public libicu.so (API 31+) */
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && icu->uldn_openForContext && icu->uldn_close && kind != CH_ANDROID_INTL_NAME_CURRENCY) {
        int32_t err = 0;
        int32_t ctx = 769; /* UDISPCTX_NO_SUBSTITUTE = (UDISPCTX_TYPE_SUBSTITUTE_HANDLING(3) << 8) + 1 */
        void *ldn = icu->uldn_openForContext(loc->tag, &ctx, 1, &err);
        if (err <= 0 && ldn != NULL) {
            uint16_t buf[256];
            int32_t outLen = 0;
            err = 0;
            if (kind == CH_ANDROID_INTL_NAME_LOCALE && icu->uldn_localeDisplayName) {
                outLen = icu->uldn_localeDisplayName(ldn, code, buf, 256, &err);
            } else if (kind == CH_ANDROID_INTL_NAME_LANGUAGE && icu->uldn_languageDisplayName) {
                outLen = icu->uldn_languageDisplayName(ldn, code, buf, 256, &err);
            } else if (kind == CH_ANDROID_INTL_NAME_REGION && icu->uldn_regionDisplayName) {
                outLen = icu->uldn_regionDisplayName(ldn, code, buf, 256, &err);
            } else if (kind == CH_ANDROID_INTL_NAME_SCRIPT && icu->uldn_scriptDisplayName) {
                outLen = icu->uldn_scriptDisplayName(ldn, code, buf, 256, &err);
            } else if (kind == CH_ANDROID_INTL_NAME_CALENDAR && icu->uldn_keyValueDisplayName) {
                const char *icuCal = ch_android_icu_calendar_keyword(code);
                if (icuCal) outLen = icu->uldn_keyValueDisplayName(ldn, "calendar", icuCal, buf, 256, &err);
            }
            icu->uldn_close(ldn);
            if (err <= 0 && outLen > 0 && outLen <= 256) {
                return ch_android_text_from_utf16(buf, (size_t)outLen);
            }
        }
    }
    return empty;
}

ChAndroidText ch_android_intl_change_case(void *localePtr, const char *text, size_t length, int32_t upper) {
    if (text == NULL || length == 0) return ch_android_text_dup("", 0);
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsUCharacter && loc != NULL) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            jstring jstr = uloc ? ch_android_jstring_from_utf8(env, text, length) : NULL;
            jmethodID m = upper ? g_intl.mToUpper : g_intl.mToLower;
            jstring out = (jstr && m) ? (jstring)(*env)->CallStaticObjectMethod(env, g_intl.clsUCharacter, m, uloc, jstr) : NULL;
            ChAndroidText res = { NULL, 0 };
            if (!ch_android_clear_exception(env) && out != NULL) {
                res = ch_android_text_from_jstring(env, out);
            }
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes != NULL) return res;
        }
    }

    /* No-JVM fallback via NDK public libicu.so (API 31+) */
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && ((upper && icu->u_strToUpper) || (!upper && icu->u_strToLower))) {
        size_t u16Len = 0;
        uint16_t *u16 = ch_android_utf8_to_utf16(text, length, &u16Len);
        int32_t cap = (int32_t)(u16Len * 2 + 16);
        uint16_t *dest = (uint16_t *)malloc((size_t)cap * sizeof(uint16_t));
        if (!dest) abort();
        int32_t err = 0;
        const char *tag = (loc && loc->tag) ? loc->tag : "";
        int32_t needed = upper
            ? icu->u_strToUpper(dest, cap, u16, (int32_t)u16Len, tag, &err)
            : icu->u_strToLower(dest, cap, u16, (int32_t)u16Len, tag, &err);
        if (err == 15 && needed > 0) {
            free(dest);
            cap = needed + 1;
            dest = (uint16_t *)malloc((size_t)cap * sizeof(uint16_t));
            if (!dest) abort();
            err = 0;
            needed = upper
                ? icu->u_strToUpper(dest, cap, u16, (int32_t)u16Len, tag, &err)
                : icu->u_strToLower(dest, cap, u16, (int32_t)u16Len, tag, &err);
        }
        free(u16);
        if (err <= 0 && needed >= 0) {
            ChAndroidText res = ch_android_text_from_utf16(dest, (size_t)needed);
            free(dest);
            return res;
        }
        free(dest);
    }

    ChAndroidText dup = ch_android_text_dup(text, length);
    for (size_t i = 0; i < dup.length; i++) {
        unsigned char c = (unsigned char)dup.bytes[i];
        if (c < 0x80) dup.bytes[i] = (char)(upper ? toupper(c) : tolower(c));
    }
    return dup;
}

void ch_android_intl_week(void *localePtr, int32_t *outFirstWeekday, int32_t *outMinimumDays) {
    *outFirstWeekday = 1;
    *outMinimumDays = 1;
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    if (!loc) return;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsCalendar && g_intl.mCalGetInstanceLoc) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            if (uloc && g_intl.mULocSetKeywordValue) {
                jstring k = ch_android_jstring_from_cstr(env, "calendar");
                jstring v = ch_android_jstring_from_cstr(env, "gregorian");
                jobject gloc = (k && v) ? (*env)->CallObjectMethod(env, uloc, g_intl.mULocSetKeywordValue, k, v) : uloc;
                if (ch_android_clear_exception(env) || !gloc) gloc = uloc;
                jobject cal = (*env)->CallStaticObjectMethod(env, g_intl.clsCalendar, g_intl.mCalGetInstanceLoc, gloc);
                if (!ch_android_clear_exception(env) && cal) {
                    jint first = (*env)->CallIntMethod(env, cal, g_intl.mCalGetFirstDayOfWeek);
                    jint minDays = (*env)->CallIntMethod(env, cal, g_intl.mCalGetMinDays);
                    if (!ch_android_clear_exception(env)) {
                        *outFirstWeekday = (int32_t)first;
                        *outMinimumDays = (int32_t)minDays;
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
}

/* ---- Numbers ---- */

static ChAndroidText ch_dfs_sym(JNIEnv *env, jobject dfs, jmethodID mStr, jmethodID mChar) {
    if (mStr) {
        jstring s = (jstring)(*env)->CallObjectMethod(env, dfs, mStr);
        if (!ch_android_clear_exception(env) && s != NULL) {
            return ch_android_text_from_jstring(env, s);
        }
    }
    if (mChar) {
        jchar c = (*env)->CallCharMethod(env, dfs, mChar);
        if (!ch_android_clear_exception(env)) {
            uint16_t u = (uint16_t)c;
            return ch_android_text_from_utf16(&u, 1);
        }
    }
    ChAndroidText empty = { NULL, 0 };
    return empty;
}

ChAndroidIntlNumberSymbols ch_android_intl_number_symbols(void *localePtr) {
    ChAndroidIntlNumberSymbols result;
    memset(&result, 0, sizeof(result));
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsDFS && g_intl.mDfsGetInstance && loc != NULL) {
        if ((*env)->PushLocalFrame(env, 24) == JNI_OK) {
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            jobject dfs = uloc ? (*env)->CallStaticObjectMethod(env, g_intl.clsDFS, g_intl.mDfsGetInstance, uloc) : NULL;
            if (!ch_android_clear_exception(env) && dfs != NULL) {
                result.decimal = ch_dfs_sym(env, dfs, g_intl.mDfsDecStr, g_intl.mDfsDecChar);
                result.grouping = ch_dfs_sym(env, dfs, g_intl.mDfsGrpStr, g_intl.mDfsGrpChar);
                result.minus = ch_dfs_sym(env, dfs, g_intl.mDfsMinusStr, g_intl.mDfsMinusChar);
                result.plus = ch_dfs_sym(env, dfs, g_intl.mDfsPlusStr, g_intl.mDfsPlusChar);
                result.percent = ch_dfs_sym(env, dfs, g_intl.mDfsPctStr, g_intl.mDfsPctChar);
                if (g_intl.mDfsNaN) {
                    jstring s = (jstring)(*env)->CallObjectMethod(env, dfs, g_intl.mDfsNaN);
                    if (!ch_android_clear_exception(env) && s) result.nan = ch_android_text_from_jstring(env, s);
                }
                if (g_intl.mDfsInf) {
                    jstring s = (jstring)(*env)->CallObjectMethod(env, dfs, g_intl.mDfsInf);
                    if (!ch_android_clear_exception(env) && s) result.infinity = ch_android_text_from_jstring(env, s);
                }
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    return result;
}

ChAndroidText ch_android_intl_currency_sample(void *localePtr, const char *code, ChAndroidText *outSymbol) {
    ChAndroidText empty = { NULL, 0 };
    if (outSymbol) { outSymbol->bytes = NULL; outSymbol->length = 0; }
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    if (!loc || !code || !code[0]) return empty;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsNumberFormat && g_intl.mNfGetCurrencyInstance) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            ChAndroidText sample = { NULL, 0 };
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            jobject nf = uloc ? (*env)->CallStaticObjectMethod(env, g_intl.clsNumberFormat, g_intl.mNfGetCurrencyInstance, uloc) : NULL;
            if (!ch_android_clear_exception(env) && nf != NULL) {
                jstring jcode = ch_android_jstring_from_cstr(env, code);
                jobject cur = (jcode && g_intl.mCurrGetInstance)
                    ? (*env)->CallStaticObjectMethod(env, g_intl.clsCurrency, g_intl.mCurrGetInstance, jcode) : NULL;
                if (!ch_android_clear_exception(env) && cur != NULL) {
                    if (g_intl.mNfSetCurrency) {
                        (*env)->CallVoidMethod(env, nf, g_intl.mNfSetCurrency, cur);
                        ch_android_clear_exception(env);
                    }
                    if (outSymbol && g_intl.mCurrGetSymbol) {
                        jstring sym = (jstring)(*env)->CallObjectMethod(env, cur, g_intl.mCurrGetSymbol, uloc);
                        if (!ch_android_clear_exception(env) && sym != NULL) {
                            *outSymbol = ch_android_text_from_jstring(env, sym);
                        }
                    }
                }
                if (g_intl.mNfFormatLong) {
                    jstring formatted = (jstring)(*env)->CallObjectMethod(env, nf, g_intl.mNfFormatLong, (jlong)1);
                    if (!ch_android_clear_exception(env) && formatted != NULL) {
                        sample = ch_android_text_from_jstring(env, formatted);
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            return sample;
        }
    }
    return empty;
}

/* ---- Dates ---- */

static jobject ch_android_make_timezone(JNIEnv *env, const char *timeZone, int32_t offsetSeconds) {
    if (timeZone != NULL && timeZone[0] != '\0') {
        jstring jtz = ch_android_jstring_from_cstr(env, timeZone);
        jobject tz = jtz ? (*env)->CallStaticObjectMethod(env, g_intl.clsTimeZone, g_intl.mTzGetTimeZone, jtz) : NULL;
        if (!ch_android_clear_exception(env) && tz != NULL) return tz;
    } else {
        char buf[32];
        if (offsetSeconds == 0) {
            strcpy(buf, "GMT");
        } else {
            char sign = offsetSeconds < 0 ? '-' : '+';
            long long absSec = offsetSeconds < 0 ? -(long long)offsetSeconds : (long long)offsetSeconds;
            long long hh = absSec / 3600;
            long long mm = (absSec % 3600) / 60;
            long long ss = absSec % 60;
            if (ss == 0) {
                snprintf(buf, sizeof(buf), "GMT%c%02lld:%02lld", sign, hh, mm);
            } else {
                snprintf(buf, sizeof(buf), "GMT%c%02lld:%02lld:%02lld", sign, hh, mm, ss);
            }
        }
        jstring jtz = ch_android_jstring_from_cstr(env, buf);
        jobject tz = jtz ? (*env)->CallStaticObjectMethod(env, g_intl.clsTimeZone, g_intl.mTzGetTimeZone, jtz) : NULL;
        if (!ch_android_clear_exception(env) && tz != NULL) return tz;
    }
    jobject def = (*env)->CallStaticObjectMethod(env, g_intl.clsTimeZone, g_intl.mTzGetDefault);
    ch_android_clear_exception(env);
    return def;
}

void *ch_android_intl_date_formatter_create(void *localePtr, const char *calendar, const char *timeZone, int32_t offsetSeconds,
                                            const char *templateText, int32_t dateStyle, int32_t timeStyle) {
    ChAndroidDateFormatter *df = (ChAndroidDateFormatter *)calloc(1, sizeof(ChAndroidDateFormatter));
    if (!df) abort();
    df->base.destroy = ch_android_df_destroy;
    df->hasOffset = (timeZone == NULL) ? 1 : 0;
    df->offsetSeconds = offsetSeconds;

    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && loc != NULL) {
        if ((*env)->PushLocalFrame(env, 32) == JNI_OK) {
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            if (uloc != NULL) {
                const char *icuCal = ch_android_icu_calendar_keyword(calendar);
                if (!icuCal) icuCal = "gregorian";
                jobject calLoc = uloc;
                if (g_intl.mULocSetKeywordValue) {
                    jstring jk = ch_android_jstring_from_cstr(env, "calendar");
                    jstring jv = ch_android_jstring_from_cstr(env, icuCal);
                    jobject updated = (jk && jv) ? (*env)->CallObjectMethod(env, uloc, g_intl.mULocSetKeywordValue, jk, jv) : NULL;
                    if (!ch_android_clear_exception(env) && updated != NULL) calLoc = updated;
                }
                jobject tz = ch_android_make_timezone(env, timeZone, offsetSeconds);
                jobject cal = (tz && g_intl.mCalGetInstanceTzLoc)
                    ? (*env)->CallStaticObjectMethod(env, g_intl.clsCalendar, g_intl.mCalGetInstanceTzLoc, tz, calLoc) : NULL;
                ch_android_clear_exception(env);

                jobject fmt = NULL;
                if (templateText != NULL) {
                    jobject dtpg = (*env)->CallStaticObjectMethod(env, g_intl.clsDTPG, g_intl.mDtpgGetInstance, calLoc);
                    jstring jtpl = (!ch_android_clear_exception(env) && dtpg) ? ch_android_jstring_from_cstr(env, templateText) : NULL;
                    jstring bestPat = jtpl ? (jstring)(*env)->CallObjectMethod(env, dtpg, g_intl.mDtpgGetBestPattern, jtpl) : NULL;
                    if (!ch_android_clear_exception(env) && bestPat != NULL) {
                        fmt = (*env)->NewObject(env, g_intl.clsSimpleDateFormat, g_intl.mSdfInit, bestPat, calLoc);
                        ch_android_clear_exception(env);
                    }
                    if (fmt && cal && g_intl.mDfSetCalendar) {
                        (*env)->CallVoidMethod(env, fmt, g_intl.mDfSetCalendar, cal);
                        ch_android_clear_exception(env);
                    }
                    if (fmt && tz && g_intl.mDfSetTimeZone) {
                        (*env)->CallVoidMethod(env, fmt, g_intl.mDfSetTimeZone, tz);
                        ch_android_clear_exception(env);
                    }
                } else {
                    jint ds = ch_android_date_style(dateStyle);
                    jint ts = ch_android_date_style(timeStyle);
                    if (cal) {
                        if (ds >= 0 && ts >= 0) {
                            fmt = (*env)->CallStaticObjectMethod(env, g_intl.clsDateFormat, g_intl.mDfGetDateTime, cal, ds, ts, calLoc);
                        } else if (ds >= 0) {
                            fmt = (*env)->CallStaticObjectMethod(env, g_intl.clsDateFormat, g_intl.mDfGetDate, cal, ds, calLoc);
                        } else if (ts >= 0) {
                            fmt = (*env)->CallStaticObjectMethod(env, g_intl.clsDateFormat, g_intl.mDfGetTime, cal, ts, calLoc);
                        } else {
                            jstring emptyPat = ch_android_jstring_from_cstr(env, "");
                            fmt = emptyPat ? (*env)->NewObject(env, g_intl.clsSimpleDateFormat, g_intl.mSdfInit, emptyPat, calLoc) : NULL;
                        }
                        ch_android_clear_exception(env);
                        if (fmt && tz && g_intl.mDfSetTimeZone) {
                            (*env)->CallVoidMethod(env, fmt, g_intl.mDfSetTimeZone, tz);
                            ch_android_clear_exception(env);
                        }
                    }
                }
                if (fmt) df->formatter = (*env)->NewGlobalRef(env, fmt);
                if (calLoc) df->locale = (*env)->NewGlobalRef(env, calLoc);
                if (tz) df->timeZone = (*env)->NewGlobalRef(env, tz);
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    return df;
}

void *ch_android_intl_date_formatter_for_pattern(void *sourcePtr, const char *pattern) {
    ChAndroidDateFormatter *src = (ChAndroidDateFormatter *)sourcePtr;
    ChAndroidDateFormatter *df = (ChAndroidDateFormatter *)calloc(1, sizeof(ChAndroidDateFormatter));
    if (!df) abort();
    df->base.destroy = ch_android_df_destroy;
    if (src) {
        df->hasOffset = src->hasOffset;
        df->offsetSeconds = src->offsetSeconds;
    }
    if (pattern) df->patternFallback = strdup(pattern);

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && src && src->locale && pattern) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            jstring jpat = ch_android_jstring_from_cstr(env, pattern);
            jobject fmt = jpat ? (*env)->NewObject(env, g_intl.clsSimpleDateFormat, g_intl.mSdfInit, jpat, src->locale) : NULL;
            if (!ch_android_clear_exception(env) && fmt != NULL) {
                if (src->timeZone && g_intl.mCalGetInstanceTzLoc) {
                    jobject cal = (*env)->CallStaticObjectMethod(env, g_intl.clsCalendar, g_intl.mCalGetInstanceTzLoc, src->timeZone, src->locale);
                    if (!ch_android_clear_exception(env) && cal && g_intl.mDfSetCalendar) {
                        (*env)->CallVoidMethod(env, fmt, g_intl.mDfSetCalendar, cal);
                        ch_android_clear_exception(env);
                    }
                    if (g_intl.mDfSetTimeZone) {
                        (*env)->CallVoidMethod(env, fmt, g_intl.mDfSetTimeZone, src->timeZone);
                        ch_android_clear_exception(env);
                    }
                }
                df->formatter = (*env)->NewGlobalRef(env, fmt);
                df->locale = (*env)->NewGlobalRef(env, src->locale);
                if (src->timeZone) df->timeZone = (*env)->NewGlobalRef(env, src->timeZone);
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    return df;
}

ChAndroidText ch_android_intl_date_formatter_pattern(void *formatterPtr) {
    ChAndroidDateFormatter *df = (ChAndroidDateFormatter *)formatterPtr;
    ChAndroidText empty = { NULL, 0 };
    if (!df) return empty;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && df->formatter && g_intl.clsSimpleDateFormat && g_intl.mSdfToPattern) {
        if ((*env)->PushLocalFrame(env, 8) == JNI_OK) {
            ChAndroidText res = { NULL, 0 };
            if ((*env)->IsInstanceOf(env, df->formatter, g_intl.clsSimpleDateFormat)) {
                jstring pat = (jstring)(*env)->CallObjectMethod(env, df->formatter, g_intl.mSdfToPattern);
                if (!ch_android_clear_exception(env) && pat) res = ch_android_text_from_jstring(env, pat);
            }
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes) return res;
        }
    }
    if (df->patternFallback) return ch_android_text_dup(df->patternFallback, strlen(df->patternFallback));
    return ch_android_text_dup("y-M-d", 5);
}

ChAndroidText ch_android_intl_date_format(void *formatterPtr, double secondsSince1970) {
    ChAndroidDateFormatter *df = (ChAndroidDateFormatter *)formatterPtr;
    ChAndroidText empty = { NULL, 0 };
    if (!df) return empty;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && df->formatter && g_intl.mDfFormat && g_intl.clsDate && g_intl.mDateInit) {
        if ((*env)->PushLocalFrame(env, 8) == JNI_OK) {
            jlong ms = (jlong)llround(secondsSince1970 * 1000.0);
            jobject jdate = (*env)->NewObject(env, g_intl.clsDate, g_intl.mDateInit, ms);
            jstring out = (!ch_android_clear_exception(env) && jdate)
                ? (jstring)(*env)->CallObjectMethod(env, df->formatter, g_intl.mDfFormat, jdate) : NULL;
            ChAndroidText res = { NULL, 0 };
            if (!ch_android_clear_exception(env) && out) res = ch_android_text_from_jstring(env, out);
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes) return res;
        }
    }
    /* No-JVM ISO-like fallback */
    time_t t = (time_t)floor(secondsSince1970) + (df->hasOffset ? df->offsetSeconds : 0);
    struct tm tmVal;
    if (df->hasOffset) gmtime_r(&t, &tmVal); else localtime_r(&t, &tmVal);
    char buf[64];
    size_t n = strftime(buf, sizeof(buf), "%Y-%m-%d %H:%M:%S", &tmVal);
    return ch_android_text_dup(buf, n);
}

ChAndroidText ch_android_intl_date_pattern_from_template(void *localePtr, const char *templateText) {
    ChAndroidText empty = { NULL, 0 };
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    if (!loc || !templateText) return empty;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsDTPG && g_intl.mDtpgGetInstance && g_intl.mDtpgGetBestPattern) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            ChAndroidText res = { NULL, 0 };
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            jobject dtpg = uloc ? (*env)->CallStaticObjectMethod(env, g_intl.clsDTPG, g_intl.mDtpgGetInstance, uloc) : NULL;
            jstring jtpl = (!ch_android_clear_exception(env) && dtpg) ? ch_android_jstring_from_cstr(env, templateText) : NULL;
            jstring pat = jtpl ? (jstring)(*env)->CallObjectMethod(env, dtpg, g_intl.mDtpgGetBestPattern, jtpl) : NULL;
            if (!ch_android_clear_exception(env) && pat) res = ch_android_text_from_jstring(env, pat);
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes) return res;
        }
    }
    return empty;
}

/* ---- Relative time ---- */

void *ch_android_intl_relative_formatter_create(void *localePtr, int32_t usesNames, int32_t unitsStyle) {
    ChAndroidRelFormatter *rtf = (ChAndroidRelFormatter *)calloc(1, sizeof(ChAndroidRelFormatter));
    if (!rtf) abort();
    rtf->base.destroy = ch_android_rtf_destroy;
    rtf->usesNames = usesNames;
    rtf->unitsStyle = unitsStyle;

    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && loc && g_intl.clsRTF && g_intl.mRtfGetInstance && g_intl.ctxCapNone) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            jobject uloc = ch_android_locale_get_ulocale(env, loc);
            jobject style = g_intl.rtfStyleLong;
            if (unitsStyle == CH_ANDROID_INTL_UNITS_SHORT) style = g_intl.rtfStyleShort;
            else if (unitsStyle == CH_ANDROID_INTL_UNITS_ABBREVIATED) style = g_intl.rtfStyleNarrow;
            if (uloc && style) {
                jobject obj = (*env)->CallStaticObjectMethod(env, g_intl.clsRTF, g_intl.mRtfGetInstance,
                                                             uloc, NULL, style, g_intl.ctxCapNone);
                if (!ch_android_clear_exception(env) && obj != NULL) {
                    rtf->formatter = (*env)->NewGlobalRef(env, obj);
                }
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    return rtf;
}

ChAndroidText ch_android_intl_relative_format(void *formatterPtr, int32_t unit, int64_t value) {
    ChAndroidRelFormatter *rtf = (ChAndroidRelFormatter *)formatterPtr;
    if (!rtf) return ch_android_text_dup("", 0);

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && rtf->formatter) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            ChAndroidText res = { NULL, 0 };
            if (rtf->usesNames && value >= -1 && value <= 1 && g_intl.mRtfFormatAbs) {
                jobject absUnit = NULL;
                jobject dir = NULL;
                if (unit == CH_ANDROID_INTL_UNIT_SECOND && value == 0) {
                    absUnit = g_intl.rtfAbsNow;
                    dir = g_intl.rtfDirPlain;
                } else {
                    switch (unit) {
                    case CH_ANDROID_INTL_UNIT_YEAR: absUnit = g_intl.rtfAbsYear; break;
                    case CH_ANDROID_INTL_UNIT_MONTH: absUnit = g_intl.rtfAbsMonth; break;
                    case CH_ANDROID_INTL_UNIT_WEEK: absUnit = g_intl.rtfAbsWeek; break;
                    case CH_ANDROID_INTL_UNIT_DAY: absUnit = g_intl.rtfAbsDay; break;
                    default: break;
                    }
                    dir = (value < 0) ? g_intl.rtfDirLast : (value == 0 ? g_intl.rtfDirThis : g_intl.rtfDirNext);
                }
                if (absUnit && dir) {
                    jstring out = (jstring)(*env)->CallObjectMethod(env, rtf->formatter, g_intl.mRtfFormatAbs, dir, absUnit);
                    if (!ch_android_clear_exception(env) && out != NULL) {
                        ChAndroidText t = ch_android_text_from_jstring(env, out);
                        if (t.bytes && t.length > 0) res = t;
                        else free(t.bytes);
                    }
                }
            }
            if (res.bytes == NULL && g_intl.mRtfFormatRel) {
                jobject relUnit = g_intl.rtfRelSeconds;
                switch (unit) {
                case CH_ANDROID_INTL_UNIT_YEAR: relUnit = g_intl.rtfRelYears; break;
                case CH_ANDROID_INTL_UNIT_MONTH: relUnit = g_intl.rtfRelMonths; break;
                case CH_ANDROID_INTL_UNIT_WEEK: relUnit = g_intl.rtfRelWeeks; break;
                case CH_ANDROID_INTL_UNIT_DAY: relUnit = g_intl.rtfRelDays; break;
                case CH_ANDROID_INTL_UNIT_HOUR: relUnit = g_intl.rtfRelHours; break;
                case CH_ANDROID_INTL_UNIT_MINUTE: relUnit = g_intl.rtfRelMinutes; break;
                default: break;
                }
                jobject dir = (value < 0) ? g_intl.rtfDirLast : g_intl.rtfDirNext;
                double qty = (value < 0) ? (double)(-value) : (double)value;
                if (relUnit && dir) {
                    jstring out = (jstring)(*env)->CallObjectMethod(env, rtf->formatter, g_intl.mRtfFormatRel, qty, dir, relUnit);
                    if (!ch_android_clear_exception(env) && out != NULL) {
                        res = ch_android_text_from_jstring(env, out);
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            if (res.bytes != NULL) return res;
        }
    }
    /* No-JVM English fallback */
    static const char *const names[] = { "year", "month", "week", "day", "hour", "minute", "second" };
    const char *u = (unit >= 0 && unit <= 6) ? names[unit] : "second";
    char buf[64];
    long long av = value < 0 ? -(long long)value : (long long)value;
    int n = (value < 0)
        ? snprintf(buf, sizeof(buf), "%lld %s%s ago", av, u, av == 1 ? "" : "s")
        : snprintf(buf, sizeof(buf), "in %lld %s%s", av, u, av == 1 ? "" : "s");
    return ch_android_text_dup(buf, n > 0 ? (size_t)n : 0);
}

/* ---- Collation ---- */

int32_t ch_android_intl_compare(void *localePtr, const char *a, size_t aLength, const char *b, size_t bLength, int32_t options) {
    ChAndroidLocale *loc = (ChAndroidLocale *)localePtr;
    const int ignoresCase = (options & CH_ANDROID_INTL_IGNORE_CASE) != 0;
    const int ignoresDiacritics = (options & CH_ANDROID_INTL_IGNORE_DIACRITICS) != 0;
    const int numeric = (options & CH_ANDROID_INTL_NUMERIC) != 0;

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && loc && g_intl.clsCollator && g_intl.mColGetInstance && g_intl.mColCompare) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            int done = 0;
            int32_t cmpResult = 0;
            int slot = options & 7;
            jobject col = loc->collators[slot];
            if (col == NULL) {
                jobject uloc = ch_android_locale_get_ulocale(env, loc);
                jobject fresh = uloc ? (*env)->CallStaticObjectMethod(env, g_intl.clsCollator, g_intl.mColGetInstance, uloc) : NULL;
                if (!ch_android_clear_exception(env) && fresh != NULL) {
                    /* Collator.CANONICAL_DECOMPOSITION = 17: ensures precomposed and decomposed forms compare equal (as in ibex-jsi). */
                    if (g_intl.mColSetDecomposition) {
                        (*env)->CallVoidMethod(env, fresh, g_intl.mColSetDecomposition, (jint)17);
                        ch_android_clear_exception(env);
                    }
                    /* Collator.PRIMARY = 0, SECONDARY = 1, TERTIARY = 2 */
                    jint strength = 2;
                    if (ignoresCase && ignoresDiacritics) strength = 0;
                    else if (ignoresCase) strength = 1;
                    else if (ignoresDiacritics) strength = 0; /* + caseLevel = true */
                    if (g_intl.mColSetStrength) {
                        (*env)->CallVoidMethod(env, fresh, g_intl.mColSetStrength, strength);
                        ch_android_clear_exception(env);
                    }
                    if (g_intl.clsRuleBasedCollator && (*env)->IsInstanceOf(env, fresh, g_intl.clsRuleBasedCollator)) {
                        if (!ignoresCase && ignoresDiacritics && g_intl.mRbcSetCaseLevel) {
                            (*env)->CallVoidMethod(env, fresh, g_intl.mRbcSetCaseLevel, JNI_TRUE);
                            ch_android_clear_exception(env);
                        }
                        if (numeric && g_intl.mRbcSetNumeric) {
                            (*env)->CallVoidMethod(env, fresh, g_intl.mRbcSetNumeric, JNI_TRUE);
                            ch_android_clear_exception(env);
                        }
                    }
                    loc->collators[slot] = (*env)->NewGlobalRef(env, fresh);
                    col = loc->collators[slot];
                }
            }
            if (col != NULL) {
                jstring ja = ch_android_jstring_from_utf8(env, a, aLength);
                jstring jb = ja ? ch_android_jstring_from_utf8(env, b, bLength) : NULL;
                if (ja && jb) {
                    jint r = (*env)->CallIntMethod(env, col, g_intl.mColCompare, ja, jb);
                    if (!ch_android_clear_exception(env)) {
                        cmpResult = r < 0 ? -1 : (r > 0 ? 1 : 0);
                        done = 1;
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            if (done) return cmpResult;
        }
    }

    /* No-JVM fallback via NDK public libicu.so (API 31+) */
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && icu->ucol_open && icu->ucol_close && icu->ucol_strcoll) {
        int32_t err = 0;
        const char *tag = (loc && loc->tag) ? loc->tag : "en_US";
        void *col = icu->ucol_open(tag, &err);
        if (err <= 0 && col != NULL) {
            if (icu->ucol_setStrength) {
                int32_t st = (ignoresCase && ignoresDiacritics) ? 0 : (ignoresCase ? 1 : (ignoresDiacritics ? 0 : 2));
                icu->ucol_setStrength(col, st);
            }
            if (icu->ucol_setAttribute) {
                int32_t aerr = 0;
                /* UCOL_NORMALIZATION_MODE = 4, UCOL_CASE_LEVEL = 3, UCOL_NUMERIC_COLLATION = 7, UCOL_ON = 17 */
                icu->ucol_setAttribute(col, 4, 17, &aerr);
                aerr = 0;
                if (!ignoresCase && ignoresDiacritics) icu->ucol_setAttribute(col, 3, 17, &aerr);
                aerr = 0;
                if (numeric) icu->ucol_setAttribute(col, 7, 17, &aerr);
            }
            size_t al = 0, bl = 0;
            uint16_t *au = ch_android_utf8_to_utf16(a, aLength, &al);
            uint16_t *bu = ch_android_utf8_to_utf16(b, bLength, &bl);
            int32_t r = icu->ucol_strcoll(col, au, (int32_t)al, bu, (int32_t)bl);
            free(au);
            free(bu);
            icu->ucol_close(col);
            return r < 0 ? -1 : (r > 0 ? 1 : 0);
        }
    }

    /* Pure byte fallback */
    size_t minLen = aLength < bLength ? aLength : bLength;
    int cmp = minLen > 0 ? memcmp(a, b, minLen) : 0;
    if (cmp == 0) cmp = (aLength < bLength) ? -1 : (aLength > bLength ? 1 : 0);
    return cmp < 0 ? -1 : (cmp > 0 ? 1 : 0);
}

/* ---- Text segmentation (BreakIterator) ---- */

void *ch_android_intl_string_create(const char *text, size_t length, size_t *outUTF16Length) {
    ChAndroidString *s = (ChAndroidString *)calloc(1, sizeof(ChAndroidString));
    if (!s) abort();
    s->base.destroy = ch_android_string_destroy;
    s->units = ch_android_utf8_to_utf16(text, length, &s->count);
    if (outUTF16Length) *outUTF16Length = s->count;
    return s;
}

void ch_android_intl_segments(void *stringPtr, size_t start, size_t count, int32_t kind,
                              ChAndroidSegmentVisitor visit, void *context) {
    ChAndroidString *s = (ChAndroidString *)stringPtr;
    if (!s || !visit || count == 0 || start >= s->count) return;
    if (start + count > s->count) count = s->count - start;
    const uint16_t *slice = s->units + start;

    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && ch_android_intl_ensure_ids(env) && g_intl.clsBreakIterator && g_intl.mBiSetText && g_intl.mBiFirst && g_intl.mBiNext) {
        if ((*env)->PushLocalFrame(env, 16) == JNI_OK) {
            int done = 0;
            jobject defLoc = g_intl.mULocGetDefault
                ? (*env)->CallStaticObjectMethod(env, g_intl.clsULocale, g_intl.mULocGetDefault) : NULL;
            ch_android_clear_exception(env);
            jmethodID getter = g_intl.mBiGetChar;
            if (kind == CH_ANDROID_INTL_WORDS) getter = g_intl.mBiGetWord;
            else if (kind == CH_ANDROID_INTL_SENTENCES) getter = g_intl.mBiGetSentence;
            jobject bi = (defLoc && getter)
                ? (*env)->CallStaticObjectMethod(env, g_intl.clsBreakIterator, getter, defLoc) : NULL;
            if (!ch_android_clear_exception(env) && bi != NULL) {
                jstring jslice = ch_android_jstring_from_utf16(env, slice, (int32_t)count);
                if (jslice != NULL) {
                    (*env)->CallVoidMethod(env, bi, g_intl.mBiSetText, jslice);
                    if (!ch_android_clear_exception(env)) {
                        jint prev = (*env)->CallIntMethod(env, bi, g_intl.mBiFirst);
                        while (!ch_android_clear_exception(env)) {
                            jint next = (*env)->CallIntMethod(env, bi, g_intl.mBiNext);
                            if (ch_android_clear_exception(env) || next == -1 /* BreakIterator.DONE */) break;
                            if (next > prev) {
                                int emit = 1;
                                if (kind == CH_ANDROID_INTL_WORDS && g_intl.mBiGetRuleStatus) {
                                    /* BreakIterator.WORD_NONE_LIMIT == 100 */
                                    jint st = (*env)->CallIntMethod(env, bi, g_intl.mBiGetRuleStatus);
                                    if (ch_android_clear_exception(env) || st < 100) emit = 0;
                                }
                                if (emit) visit(start + (size_t)prev, (size_t)(next - prev), context);
                            }
                            prev = next;
                        }
                        done = 1;
                    }
                }
            }
            (*env)->PopLocalFrame(env, NULL);
            if (done) return;
        }
    }

    /* No-JVM fallback via NDK public libicu.so (API 31+) */
    const ChAndroidLibIcu *icu = ch_android_libicu();
    if (icu && icu->ubrk_open && icu->ubrk_close && icu->ubrk_first && icu->ubrk_next) {
        /* UBRK_CHARACTER = 0, UBRK_WORD = 1, UBRK_SENTENCE = 3 */
        int32_t type = (kind == CH_ANDROID_INTL_WORDS) ? 1 : (kind == CH_ANDROID_INTL_SENTENCES ? 3 : 0);
        int32_t err = 0;
        void *bi = icu->ubrk_open(type, "", slice, (int32_t)count, &err);
        if (err <= 0 && bi != NULL) {
            int32_t prev = icu->ubrk_first(bi);
            for (;;) {
                int32_t next = icu->ubrk_next(bi);
                if (next == -1) break;
                if (next > prev) {
                    int emit = 1;
                    if (kind == CH_ANDROID_INTL_WORDS && icu->ubrk_getRuleStatus) {
                        if (icu->ubrk_getRuleStatus(bi) < 100) emit = 0;
                    }
                    if (emit) visit(start + (size_t)prev, (size_t)(next - prev), context);
                }
                prev = next;
            }
            icu->ubrk_close(bi);
            return;
        }
    }

    /* Code-point fallback when neither JVM nor libicu.so is available */
    if (kind == CH_ANDROID_INTL_SENTENCES) {
        visit(start, count, context);
        return;
    }
    size_t i = 0;
    while (i < count) {
        size_t step = 1;
        if (slice[i] >= 0xD800 && slice[i] <= 0xDBFF && i + 1 < count && slice[i + 1] >= 0xDC00 && slice[i + 1] <= 0xDFFF) {
            step = 2;
        }
        visit(start + i, step, context);
        i += step;
    }
}

#endif /* __ANDROID__ */
