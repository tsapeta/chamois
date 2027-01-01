// @ref LLP 0006#start-without-foundation -- Android JVM discovery, thread attachment, and UTF-8/UTF-16 JNI helpers
#if defined(__ANDROID__)

#include "AndroidInternal.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

static _Atomic(JavaVM *) g_ch_java_vm = NULL;
static pthread_once_t g_detach_key_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_detach_key;

static void ch_android_thread_detach(void *value) {
    JavaVM *vm = (JavaVM *)value;
    if (vm != NULL) {
        (*vm)->DetachCurrentThread(vm);
    }
}

static void ch_android_init_detach_key(void) {
    pthread_key_create(&g_detach_key, ch_android_thread_detach);
}

void chamois_android_set_java_vm(void *vm) {
    atomic_store_explicit(&g_ch_java_vm, (JavaVM *)vm, memory_order_release);
}

static void ch_android_probe_jvm_once(void) {
    if (atomic_load_explicit(&g_ch_java_vm, memory_order_acquire) != NULL) return;
    typedef jint (*GetCreatedVMsFn)(JavaVM **, jsize, jsize *);
    GetCreatedVMsFn fn = (GetCreatedVMsFn)dlsym(RTLD_DEFAULT, "JNI_GetCreatedJavaVMs");
    if (fn == NULL) return;
    JavaVM *vm = NULL;
    jsize count = 0;
    if (fn(&vm, 1, &count) == JNI_OK && count > 0 && vm != NULL) {
        JavaVM *expected = NULL;
        atomic_compare_exchange_strong_explicit(&g_ch_java_vm, &expected, vm, memory_order_acq_rel, memory_order_acquire);
    }
}

void *chamois_android_get_java_vm(void) {
    JavaVM *vm = atomic_load_explicit(&g_ch_java_vm, memory_order_acquire);
    if (vm != NULL) return vm;
    static pthread_once_t probe_once = PTHREAD_ONCE_INIT;
    pthread_once(&probe_once, ch_android_probe_jvm_once);
    return atomic_load_explicit(&g_ch_java_vm, memory_order_acquire);
}

JNIEnv *ch_android_jni_env(void) {
    JavaVM *vm = (JavaVM *)chamois_android_get_java_vm();
    if (vm == NULL) return NULL;
    JNIEnv *env = NULL;
    jint status = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_OK) return env;
    if (status == JNI_EDETACHED) {
        pthread_once(&g_detach_key_once, ch_android_init_detach_key);
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) == JNI_OK && env != NULL) {
            pthread_setspecific(g_detach_key, vm);
            return env;
        }
    }
    return NULL;
}

int ch_android_clear_exception(JNIEnv *env) {
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return 1;
    }
    return 0;
}

jclass ch_android_find_global_class(JNIEnv *env, const char *name) {
    jclass local = (*env)->FindClass(env, name);
    if (ch_android_clear_exception(env) || local == NULL) return NULL;
    jclass global = (jclass)(*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    return global;
}

void ch_android_release(void *object) {
    if (object == NULL) return;
    ChAndroidObject *header = (ChAndroidObject *)object;
    if (header->destroy != NULL) {
        header->destroy(object);
    } else {
        free(object);
    }
}

/* Decodes UTF-8 / WTF-8 bytes into a newly allocated UTF-16 buffer (preserving lone surrogates and NULs). */
uint16_t *ch_android_utf8_to_utf16(const char *bytes, size_t length, size_t *outUnits) {
    if (length == 0 || bytes == NULL) {
        *outUnits = 0;
        uint16_t *empty = (uint16_t *)malloc(sizeof(uint16_t));
        if (!empty) abort();
        empty[0] = 0;
        return empty;
    }
    uint16_t *out = (uint16_t *)malloc((length + 1) * sizeof(uint16_t));
    if (!out) abort();
    const uint8_t *p = (const uint8_t *)bytes;
    size_t i = 0;
    size_t n = 0;
    while (i < length) {
        uint8_t b0 = p[i];
        if (b0 < 0x80) {
            out[n++] = (uint16_t)b0;
            i += 1;
        } else if ((b0 & 0xE0) == 0xC0 && i + 1 < length && (p[i + 1] & 0xC0) == 0x80) {
            uint32_t cp = ((uint32_t)(b0 & 0x1F) << 6) | (uint32_t)(p[i + 1] & 0x3F);
            out[n++] = (cp >= 0x80) ? (uint16_t)cp : 0xFFFD;
            i += 2;
        } else if ((b0 & 0xF0) == 0xE0 && i + 2 < length && (p[i + 1] & 0xC0) == 0x80 && (p[i + 2] & 0xC0) == 0x80) {
            uint32_t cp = ((uint32_t)(b0 & 0x0F) << 12) | ((uint32_t)(p[i + 1] & 0x3F) << 6) | (uint32_t)(p[i + 2] & 0x3F);
            out[n++] = (cp >= 0x800) ? (uint16_t)cp : 0xFFFD;
            i += 3;
        } else if ((b0 & 0xF8) == 0xF0 && i + 3 < length && (p[i + 1] & 0xC0) == 0x80 &&
                   (p[i + 2] & 0xC0) == 0x80 && (p[i + 3] & 0xC0) == 0x80) {
            uint32_t cp = ((uint32_t)(b0 & 0x07) << 18) | ((uint32_t)(p[i + 1] & 0x3F) << 12) |
                          ((uint32_t)(p[i + 2] & 0x3F) << 6) | (uint32_t)(p[i + 3] & 0x3F);
            if (cp >= 0x10000 && cp <= 0x10FFFF) {
                cp -= 0x10000;
                out[n++] = (uint16_t)(0xD800 + (cp >> 10));
                out[n++] = (uint16_t)(0xDC00 + (cp & 0x3FF));
            } else {
                out[n++] = 0xFFFD;
            }
            i += 4;
        } else {
            out[n++] = 0xFFFD;
            i += 1;
        }
    }
    out[n] = 0;
    *outUnits = n;
    return out;
}

/* Encodes UTF-16 code units into standard UTF-8 (WTF-8 for lone surrogates). */
ChAndroidText ch_android_text_from_utf16(const uint16_t *units, size_t count) {
    ChAndroidText res = { NULL, 0 };
    size_t cap = count * 3 + 1;
    uint8_t *buf = (uint8_t *)malloc(cap);
    if (!buf) abort();
    size_t out = 0;
    size_t i = 0;
    while (i < count) {
        uint32_t cp = units[i++];
        if (cp >= 0xD800 && cp <= 0xDBFF && i < count && units[i] >= 0xDC00 && units[i] <= 0xDFFF) {
            uint32_t lo = units[i++];
            cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
        }
        if (cp < 0x80) {
            buf[out++] = (uint8_t)cp;
        } else if (cp < 0x800) {
            buf[out++] = (uint8_t)(0xC0 | (cp >> 6));
            buf[out++] = (uint8_t)(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            buf[out++] = (uint8_t)(0xE0 | (cp >> 12));
            buf[out++] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
            buf[out++] = (uint8_t)(0x80 | (cp & 0x3F));
        } else {
            buf[out++] = (uint8_t)(0xF0 | (cp >> 18));
            buf[out++] = (uint8_t)(0x80 | ((cp >> 12) & 0x3F));
            buf[out++] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
            buf[out++] = (uint8_t)(0x80 | (cp & 0x3F));
        }
    }
    buf[out] = 0;
    res.bytes = (char *)buf;
    res.length = out;
    return res;
}

ChAndroidText ch_android_text_dup(const char *bytes, size_t length) {
    ChAndroidText res = { NULL, 0 };
    if (bytes == NULL) return res;
    char *copy = (char *)malloc(length + 1);
    if (!copy) abort();
    if (length > 0) memcpy(copy, bytes, length);
    copy[length] = 0;
    res.bytes = copy;
    res.length = length;
    return res;
}

jstring ch_android_jstring_from_utf16(JNIEnv *env, const uint16_t *units, int32_t length) {
    static const jchar empty[1] = { 0 };
    jstring s = (*env)->NewString(env, (units != NULL && length > 0) ? (const jchar *)units : empty, (jsize)length);
    if (ch_android_clear_exception(env)) return NULL;
    return s;
}

jstring ch_android_jstring_from_utf8(JNIEnv *env, const char *bytes, size_t length) {
    if (bytes == NULL || length == 0) {
        return ch_android_jstring_from_utf16(env, NULL, 0);
    }
    uint16_t stackBuf[256];
    if (length <= 256) {
        /* Fast ASCII path */
        size_t i = 0;
        for (; i < length; i++) {
            uint8_t c = (uint8_t)bytes[i];
            if (c >= 0x80) break;
            stackBuf[i] = c;
        }
        if (i == length) {
            return ch_android_jstring_from_utf16(env, stackBuf, (int32_t)length);
        }
    }
    size_t u16Len = 0;
    uint16_t *u16 = ch_android_utf8_to_utf16(bytes, length, &u16Len);
    jstring s = ch_android_jstring_from_utf16(env, u16, (int32_t)u16Len);
    free(u16);
    return s;
}

jstring ch_android_jstring_from_cstr(JNIEnv *env, const char *cstr) {
    if (cstr == NULL) return NULL;
    return ch_android_jstring_from_utf8(env, cstr, strlen(cstr));
}

ChAndroidText ch_android_text_from_jstring(JNIEnv *env, jstring jstr) {
    ChAndroidText res = { NULL, 0 };
    if (jstr == NULL) return res;
    jsize u16Len = (*env)->GetStringLength(env, jstr);
    if (u16Len <= 0) {
        return ch_android_text_dup("", 0);
    }
    uint16_t stackBuf[256];
    uint16_t *buf = ((size_t)u16Len <= 256) ? stackBuf : (uint16_t *)malloc((size_t)u16Len * sizeof(uint16_t));
    if (!buf) abort();
    (*env)->GetStringRegion(env, jstr, 0, u16Len, (jchar *)buf);
    if (ch_android_clear_exception(env)) {
        if (buf != stackBuf) free(buf);
        return res;
    }
    res = ch_android_text_from_utf16(buf, (size_t)u16Len);
    if (buf != stackBuf) free(buf);
    return res;
}

/* ---- Optional NDK public `libicu.so` loader (API 31+, used only when no JVM is running) ---- */

static ChAndroidLibIcu g_libicu;
static pthread_once_t g_libicu_once = PTHREAD_ONCE_INIT;

static void ch_android_load_libicu(void) {
    void *h = dlopen("libicu.so", RTLD_LAZY | RTLD_LOCAL);
    if (h == NULL) return;
    g_libicu.handle = h;
#define CH_LOAD_ICU(sym) *(void **)(&g_libicu.sym) = dlsym(h, #sym)
    CH_LOAD_ICU(unorm2_getNFCInstance);
    CH_LOAD_ICU(unorm2_getNFDInstance);
    CH_LOAD_ICU(unorm2_getNFKCInstance);
    CH_LOAD_ICU(unorm2_getNFKDInstance);
    CH_LOAD_ICU(unorm2_normalize);
    CH_LOAD_ICU(u_strToUpper);
    CH_LOAD_ICU(u_strToLower);
    CH_LOAD_ICU(uloc_getDefault);
    CH_LOAD_ICU(uloc_countAvailable);
    CH_LOAD_ICU(uloc_getAvailable);
    CH_LOAD_ICU(uldn_openForContext);
    CH_LOAD_ICU(uldn_close);
    CH_LOAD_ICU(uldn_localeDisplayName);
    CH_LOAD_ICU(uldn_languageDisplayName);
    CH_LOAD_ICU(uldn_regionDisplayName);
    CH_LOAD_ICU(uldn_scriptDisplayName);
    CH_LOAD_ICU(uldn_keyValueDisplayName);
    CH_LOAD_ICU(ucol_open);
    CH_LOAD_ICU(ucol_close);
    CH_LOAD_ICU(ucol_setStrength);
    CH_LOAD_ICU(ucol_setAttribute);
    CH_LOAD_ICU(ucol_strcoll);
    CH_LOAD_ICU(ubrk_open);
    CH_LOAD_ICU(ubrk_close);
    CH_LOAD_ICU(ubrk_first);
    CH_LOAD_ICU(ubrk_next);
    CH_LOAD_ICU(ubrk_getRuleStatus);
#undef CH_LOAD_ICU
    g_libicu.loaded = 1;
}

const ChAndroidLibIcu *ch_android_libicu(void) {
    pthread_once(&g_libicu_once, ch_android_load_libicu);
    return g_libicu.loaded ? &g_libicu : NULL;
}

#endif /* __ANDROID__ */
