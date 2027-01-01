// @ref LLP 0001#regexp-tiers -- ICU runs only the patterns that ch_re_compile refuses, and matches that reach its limits
// @ref LLP 0006#start-without-foundation -- Android uses ART's java.util.regex.Pattern (backed by system ICU) via JNI
#include "RegExpABI.h"

#if defined(__ANDROID__)

#include "AndroidInternal.h"
#include <pthread.h>
#include <stdlib.h>

/* java.util.regex.Pattern flags (constant since API 1) */
#define CH_JAVA_PATTERN_CASE_INSENSITIVE 0x02
#define CH_JAVA_PATTERN_MULTILINE        0x08

struct ChIcuRegex {
    jobject pattern; /* Global ref to java.util.regex.Pattern */
    int32_t groupCount;
};

typedef struct ChAndroidRegexIds {
    int ready;
    jclass clsPattern;
    jmethodID mCompile;
    jmethodID mMatcher;
    jmethodID mRegion;
    jmethodID mUseAnchoringBounds;
    jmethodID mUseTransparentBounds;
    jmethodID mLookingAt;
    jmethodID mFind;
    jmethodID mGroupCount;
    jmethodID mStart;
    jmethodID mEnd;
} ChAndroidRegexIds;

static ChAndroidRegexIds g_re_ids;
static pthread_mutex_t g_re_init_mutex = PTHREAD_MUTEX_INITIALIZER;

static int ch_android_re_ensure_ids(JNIEnv *env) {
    if (g_re_ids.ready) return 1;
    pthread_mutex_lock(&g_re_init_mutex);
    if (!g_re_ids.ready) {
        jclass pat = ch_android_find_global_class(env, "java/util/regex/Pattern");
        jclass mat = ch_android_find_global_class(env, "java/util/regex/Matcher");
        if (pat && mat) {
            g_re_ids.clsPattern = pat;
            g_re_ids.mCompile = (*env)->GetStaticMethodID(env, pat, "compile", "(Ljava/lang/String;I)Ljava/util/regex/Pattern;");
            g_re_ids.mMatcher = (*env)->GetMethodID(env, pat, "matcher", "(Ljava/lang/CharSequence;)Ljava/util/regex/Matcher;");
            g_re_ids.mRegion = (*env)->GetMethodID(env, mat, "region", "(II)Ljava/util/regex/Matcher;");
            g_re_ids.mUseAnchoringBounds = (*env)->GetMethodID(env, mat, "useAnchoringBounds", "(Z)Ljava/util/regex/Matcher;");
            g_re_ids.mUseTransparentBounds = (*env)->GetMethodID(env, mat, "useTransparentBounds", "(Z)Ljava/util/regex/Matcher;");
            g_re_ids.mLookingAt = (*env)->GetMethodID(env, mat, "lookingAt", "()Z");
            g_re_ids.mFind = (*env)->GetMethodID(env, mat, "find", "()Z");
            g_re_ids.mGroupCount = (*env)->GetMethodID(env, mat, "groupCount", "()I");
            g_re_ids.mStart = (*env)->GetMethodID(env, mat, "start", "(I)I");
            g_re_ids.mEnd = (*env)->GetMethodID(env, mat, "end", "(I)I");
            if (!ch_android_clear_exception(env) && g_re_ids.mCompile && g_re_ids.mMatcher && g_re_ids.mRegion &&
                g_re_ids.mUseAnchoringBounds && g_re_ids.mUseTransparentBounds && g_re_ids.mLookingAt &&
                g_re_ids.mFind && g_re_ids.mGroupCount && g_re_ids.mStart && g_re_ids.mEnd) {
                g_re_ids.ready = 1;
            }
        }
        if (mat) (*env)->DeleteGlobalRef(env, mat);
        if (!g_re_ids.ready && pat) {
            (*env)->DeleteGlobalRef(env, pat);
            g_re_ids.clsPattern = NULL;
        }
    }
    int ok = g_re_ids.ready;
    pthread_mutex_unlock(&g_re_init_mutex);
    return ok;
}

ChIcuRegex *ch_icu_re_open(const uint16_t *pattern, int32_t length, int32_t ignoreCase, int32_t multiline) {
    JNIEnv *env = ch_android_jni_env();
    if (env == NULL || !ch_android_re_ensure_ids(env)) return NULL;
    if ((*env)->PushLocalFrame(env, 16) != JNI_OK) return NULL;

    ChIcuRegex *result = NULL;
    jstring jpat = ch_android_jstring_from_utf16(env, pattern, length);
    if (jpat != NULL) {
        jint flags = (ignoreCase ? CH_JAVA_PATTERN_CASE_INSENSITIVE : 0) |
                     (multiline ? CH_JAVA_PATTERN_MULTILINE : 0);
        jobject compiled = (*env)->CallStaticObjectMethod(env, g_re_ids.clsPattern, g_re_ids.mCompile, jpat, flags);
        if (!ch_android_clear_exception(env) && compiled != NULL) {
            jstring empty = ch_android_jstring_from_utf16(env, NULL, 0);
            jobject matcher = empty ? (*env)->CallObjectMethod(env, compiled, g_re_ids.mMatcher, empty) : NULL;
            if (!ch_android_clear_exception(env) && matcher != NULL) {
                jint groupCount = (*env)->CallIntMethod(env, matcher, g_re_ids.mGroupCount);
                if (!ch_android_clear_exception(env)) {
                    jobject globalPat = (*env)->NewGlobalRef(env, compiled);
                    if (globalPat != NULL) {
                        result = (ChIcuRegex *)malloc(sizeof(ChIcuRegex));
                        if (!result) abort();
                        result->pattern = globalPat;
                        result->groupCount = (int32_t)groupCount;
                    }
                }
            }
        }
    }

    (*env)->PopLocalFrame(env, NULL);
    return result;
}

void ch_icu_re_close(ChIcuRegex *re) {
    if (re == NULL) return;
    if (re->pattern != NULL) {
        JNIEnv *env = ch_android_jni_env();
        if (env != NULL) {
            (*env)->DeleteGlobalRef(env, re->pattern);
        }
    }
    free(re);
}

int32_t ch_icu_re_group_count(ChIcuRegex *re) {
    return re != NULL ? re->groupCount : 0;
}

int32_t ch_icu_re_match(ChIcuRegex *re, const uint16_t *text, int32_t length, int32_t start, int32_t anchored,
                        int32_t *spans, int32_t groups) {
    if (re == NULL || re->pattern == NULL || start < 0 || start > length) return 0;
    JNIEnv *env = ch_android_jni_env();
    if (env == NULL || !ch_android_re_ensure_ids(env)) return 0;
    if ((*env)->PushLocalFrame(env, 16) != JNI_OK) return 0;

    int32_t matched = 0;
    jstring jtext = ch_android_jstring_from_utf16(env, text, length);
    if (jtext != NULL) {
        jobject matcher = (*env)->CallObjectMethod(env, re->pattern, g_re_ids.mMatcher, jtext);
        if (!ch_android_clear_exception(env) && matcher != NULL) {
            jobject r1 = (*env)->CallObjectMethod(env, matcher, g_re_ids.mRegion, (jint)start, (jint)length);
            if (!ch_android_clear_exception(env) && r1 != NULL) {
                jobject r2 = (*env)->CallObjectMethod(env, matcher, g_re_ids.mUseAnchoringBounds, JNI_FALSE);
                if (!ch_android_clear_exception(env) && r2 != NULL) {
                    jobject r3 = (*env)->CallObjectMethod(env, matcher, g_re_ids.mUseTransparentBounds, JNI_TRUE);
                    if (!ch_android_clear_exception(env) && r3 != NULL) {
                        jboolean found = anchored
                            ? (*env)->CallBooleanMethod(env, matcher, g_re_ids.mLookingAt)
                            : (*env)->CallBooleanMethod(env, matcher, g_re_ids.mFind);
                        if (!ch_android_clear_exception(env) && found) {
                            matched = 1;
                            for (int32_t g = 0; g < groups; g++) {
                                jint s = (*env)->CallIntMethod(env, matcher, g_re_ids.mStart, (jint)g);
                                jint e = (*env)->CallIntMethod(env, matcher, g_re_ids.mEnd, (jint)g);
                                if (ch_android_clear_exception(env)) {
                                    matched = 0;
                                    break;
                                }
                                spans[2 * g] = (int32_t)s;
                                spans[2 * g + 1] = (int32_t)e;
                            }
                        }
                    }
                }
            }
        }
    }

    (*env)->PopLocalFrame(env, NULL);
    return matched;
}

#endif /* __ANDROID__ */
