#ifndef CHAMOIS_ANDROID_INTERNAL_H
#define CHAMOIS_ANDROID_INTERNAL_H

#if defined(__ANDROID__)

#include "ChamoisAndroid.h"
#include <jni.h>
#include <stddef.h>
#include <stdint.h>

/* Base header of every opaque handle freed by `ch_android_release`. */
typedef struct ChAndroidObject {
    void (*destroy)(void *object);
} ChAndroidObject;

/* Returns a valid `JNIEnv *` attached to the current thread, or NULL when no JVM is active. */
JNIEnv *ch_android_jni_env(void);

/* Clears any pending Java exception and returns 1 if one was present, else 0. */
int ch_android_clear_exception(JNIEnv *env);

/* Finds a bootstrap class and returns a `NewGlobalRef` (or NULL on failure, clearing any exception). */
jclass ch_android_find_global_class(JNIEnv *env, const char *name);

/* Lossless UTF-8/WTF-8 <-> UTF-16 <-> jstring conversions (avoids JNI Modified UTF-8 crashes on emoji and NULs). */
uint16_t *ch_android_utf8_to_utf16(const char *bytes, size_t length, size_t *outUnits);
ChAndroidText ch_android_text_from_utf16(const uint16_t *units, size_t count);
ChAndroidText ch_android_text_dup(const char *bytes, size_t length);

jstring ch_android_jstring_from_utf8(JNIEnv *env, const char *bytes, size_t length);
jstring ch_android_jstring_from_cstr(JNIEnv *env, const char *cstr);
jstring ch_android_jstring_from_utf16(JNIEnv *env, const uint16_t *units, int32_t length);
ChAndroidText ch_android_text_from_jstring(JNIEnv *env, jstring jstr);

/* Optional NDK public `libicu.so` (API 31+) function table for standalone no-JVM fallback. */
typedef struct ChAndroidLibIcu {
    int loaded;
    void *handle;
    /* Normalization (unorm2.h) */
    const void *(*unorm2_getNFCInstance)(int32_t *err);
    const void *(*unorm2_getNFDInstance)(int32_t *err);
    const void *(*unorm2_getNFKCInstance)(int32_t *err);
    const void *(*unorm2_getNFKDInstance)(int32_t *err);
    int32_t (*unorm2_normalize)(const void *norm2, const uint16_t *src, int32_t length,
                                uint16_t *dest, int32_t capacity, int32_t *err);
    /* Case conversion (ustring.h) */
    int32_t (*u_strToUpper)(uint16_t *dest, int32_t destCapacity, const uint16_t *src, int32_t srcLength,
                            const char *locale, int32_t *err);
    int32_t (*u_strToLower)(uint16_t *dest, int32_t destCapacity, const uint16_t *src, int32_t srcLength,
                            const char *locale, int32_t *err);
    /* Locales (uloc.h) */
    const char *(*uloc_getDefault)(void);
    int32_t (*uloc_countAvailable)(void);
    const char *(*uloc_getAvailable)(int32_t n);
    /* Display names (uldnames.h) */
    void *(*uldn_openForContext)(const char *locale, const int32_t *contexts, int32_t length, int32_t *err);
    void (*uldn_close)(void *ldn);
    int32_t (*uldn_localeDisplayName)(const void *ldn, const char *locale, uint16_t *result, int32_t maxLen, int32_t *err);
    int32_t (*uldn_languageDisplayName)(const void *ldn, const char *lang, uint16_t *result, int32_t maxLen, int32_t *err);
    int32_t (*uldn_regionDisplayName)(const void *ldn, const char *region, uint16_t *result, int32_t maxLen, int32_t *err);
    int32_t (*uldn_scriptDisplayName)(const void *ldn, const char *script, uint16_t *result, int32_t maxLen, int32_t *err);
    int32_t (*uldn_keyValueDisplayName)(const void *ldn, const char *key, const char *value, uint16_t *result, int32_t maxLen, int32_t *err);
    /* Collator (ucol.h) */
    void *(*ucol_open)(const char *loc, int32_t *err);
    void (*ucol_close)(void *coll);
    void (*ucol_setStrength)(void *coll, int32_t newStrength);
    void (*ucol_setAttribute)(void *coll, int32_t attr, int32_t value, int32_t *err);
    int32_t (*ucol_strcoll)(const void *coll, const uint16_t *source, int32_t sourceLength,
                            const uint16_t *target, int32_t targetLength);
    /* BreakIterator (ubrk.h) */
    void *(*ubrk_open)(int32_t type, const char *locale, const uint16_t *text, int32_t textLength, int32_t *err);
    void (*ubrk_close)(void *bi);
    int32_t (*ubrk_first)(void *bi);
    int32_t (*ubrk_next)(void *bi);
    int32_t (*ubrk_getRuleStatus)(void *bi);
} ChAndroidLibIcu;

const ChAndroidLibIcu *ch_android_libicu(void);

#endif /* __ANDROID__ */
#endif /* CHAMOIS_ANDROID_INTERNAL_H */
