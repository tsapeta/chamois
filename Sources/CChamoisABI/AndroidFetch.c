// @ref LLP 0006#start-without-foundation -- Android HTTP(S) client for `fetch` via java.net.HttpURLConnection (no FoundationNetworking)
#if defined(__ANDROID__)

#include "AndroidInternal.h"
#include "ChamoisPlatform.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct ChAndroidHttpIds {
    int ready;
    jclass clsURL, clsHttpURLConnection;
    jmethodID mUrlInit, mUrlOpenConnection, mUrlToString;
    jmethodID mConnSetMethod, mConnSetReqProp, mConnSetFollowRedirects, mConnSetDoOutput;
    jmethodID mConnGetOutputStream, mConnGetResponseCode, mConnGetURL;
    jmethodID mConnGetHeaderFieldKey, mConnGetHeaderField;
    jmethodID mConnGetInputStream, mConnGetErrorStream, mConnDisconnect;
    jmethodID mOutWrite, mOutFlush, mOutClose;
    jmethodID mInRead, mInClose;
    jmethodID mThrowableGetMessage;
} ChAndroidHttpIds;

static ChAndroidHttpIds g_http;
static pthread_mutex_t g_http_init_mutex = PTHREAD_MUTEX_INITIALIZER;

static int ch_android_http_ensure_ids(JNIEnv *env) {
    if (g_http.ready) return 1;
    pthread_mutex_lock(&g_http_init_mutex);
    if (!g_http.ready) {
        if ((*env)->PushLocalFrame(env, 32) == JNI_OK) {
            g_http.clsURL = ch_android_find_global_class(env, "java/net/URL");
            g_http.clsHttpURLConnection = ch_android_find_global_class(env, "java/net/HttpURLConnection");
            jclass clsOut = (*env)->FindClass(env, "java/io/OutputStream");
            jclass clsIn = (*env)->FindClass(env, "java/io/InputStream");
            jclass clsThr = (*env)->FindClass(env, "java/lang/Throwable");
            if (g_http.clsURL && g_http.clsHttpURLConnection && clsOut && clsIn && clsThr) {
                g_http.mUrlInit = (*env)->GetMethodID(env, g_http.clsURL, "<init>", "(Ljava/lang/String;)V");
                g_http.mUrlOpenConnection = (*env)->GetMethodID(env, g_http.clsURL, "openConnection", "()Ljava/net/URLConnection;");
                g_http.mUrlToString = (*env)->GetMethodID(env, g_http.clsURL, "toString", "()Ljava/lang/String;");
                g_http.mConnSetMethod = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "setRequestMethod", "(Ljava/lang/String;)V");
                g_http.mConnSetReqProp = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "addRequestProperty", "(Ljava/lang/String;Ljava/lang/String;)V");
                g_http.mConnSetFollowRedirects = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "setInstanceFollowRedirects", "(Z)V");
                g_http.mConnSetDoOutput = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "setDoOutput", "(Z)V");
                g_http.mConnGetOutputStream = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getOutputStream", "()Ljava/io/OutputStream;");
                g_http.mConnGetResponseCode = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getResponseCode", "()I");
                g_http.mConnGetURL = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getURL", "()Ljava/net/URL;");
                g_http.mConnGetHeaderFieldKey = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getHeaderFieldKey", "(I)Ljava/lang/String;");
                g_http.mConnGetHeaderField = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getHeaderField", "(I)Ljava/lang/String;");
                g_http.mConnGetInputStream = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getInputStream", "()Ljava/io/InputStream;");
                g_http.mConnGetErrorStream = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "getErrorStream", "()Ljava/io/InputStream;");
                g_http.mConnDisconnect = (*env)->GetMethodID(env, g_http.clsHttpURLConnection, "disconnect", "()V");
                g_http.mOutWrite = (*env)->GetMethodID(env, clsOut, "write", "([BII)V");
                g_http.mOutFlush = (*env)->GetMethodID(env, clsOut, "flush", "()V");
                g_http.mOutClose = (*env)->GetMethodID(env, clsOut, "close", "()V");
                g_http.mInRead = (*env)->GetMethodID(env, clsIn, "read", "([B)I");
                g_http.mInClose = (*env)->GetMethodID(env, clsIn, "close", "()V");
                g_http.mThrowableGetMessage = (*env)->GetMethodID(env, clsThr, "getMessage", "()Ljava/lang/String;");
                if (!ch_android_clear_exception(env) && g_http.mUrlInit && g_http.mConnGetResponseCode && g_http.mInRead) {
                    g_http.ready = 1;
                }
            } else {
                ch_android_clear_exception(env);
            }
            (*env)->PopLocalFrame(env, NULL);
        }
    }
    int ok = g_http.ready;
    pthread_mutex_unlock(&g_http_init_mutex);
    return ok;
}

typedef struct ChAndroidHttpTask {
    ChAndroidObject base;
    _Atomic(int) refCount;
    _Atomic(int) cancelled;
    pthread_mutex_t connMutex;
    jobject connGlobal; /* Active HttpURLConnection global ref while running */
    char *url;
    char *method;
    char **headers;
    size_t headerCount;
    uint8_t *body;
    size_t bodyLength;
    int32_t hasBody;
    ChAndroidHttpOnResponse onResponse;
    ChAndroidHttpOnData onData;
    ChAndroidHttpOnEnd onEnd;
    ChAndroidHttpOnCleanup onCleanup;
    void *context;
} ChAndroidHttpTask;

static void ch_http_task_unref(ChAndroidHttpTask *task) {
    if (atomic_fetch_sub_explicit(&task->refCount, 1, memory_order_acq_rel) != 1) return;
    pthread_mutex_destroy(&task->connMutex);
    free(task->url);
    free(task->method);
    if (task->headers) {
        for (size_t i = 0; i < task->headerCount * 2; i++) free(task->headers[i]);
        free(task->headers);
    }
    free(task->body);
    free(task);
}

static void ch_http_task_destroy(void *obj) {
    ch_http_task_unref((ChAndroidHttpTask *)obj);
}

static ChAndroidText ch_android_take_exception_message(JNIEnv *env) {
    ChAndroidText empty = { NULL, 0 };
    jthrowable exc = (*env)->ExceptionOccurred(env);
    if (exc == NULL) return empty;
    (*env)->ExceptionClear(env);
    jstring msg = g_http.mThrowableGetMessage
        ? (jstring)(*env)->CallObjectMethod(env, exc, g_http.mThrowableGetMessage) : NULL;
    ch_android_clear_exception(env);
    ChAndroidText res = msg ? ch_android_text_from_jstring(env, msg) : ch_android_text_dup("Network error", 13);
    (*env)->DeleteLocalRef(env, msg);
    (*env)->DeleteLocalRef(env, exc);
    return res;
}

static void ch_android_http_worker(void *arg) {
    ChAndroidHttpTask *task = (ChAndroidHttpTask *)arg;
    JNIEnv *env = ch_android_jni_env();
    if (env == NULL || !ch_android_http_ensure_ids(env)) {
        task->onEnd("fetch requires an Android JVM", task->context);
        if (task->onCleanup) task->onCleanup(task->context);
        ch_http_task_unref(task);
        return;
    }

    if ((*env)->PushLocalFrame(env, 64) != JNI_OK) {
        task->onEnd("JNI local frame allocation failed", task->context);
        if (task->onCleanup) task->onCleanup(task->context);
        ch_http_task_unref(task);
        return;
    }

    char *errorMsg = NULL;
    jobject connGlobal = NULL;

    do {
        if (atomic_load_explicit(&task->cancelled, memory_order_acquire)) {
            errorMsg = strdup("cancelled");
            break;
        }
        jstring jurl = ch_android_jstring_from_cstr(env, task->url);
        jobject urlObj = jurl ? (*env)->NewObject(env, g_http.clsURL, g_http.mUrlInit, jurl) : NULL;
        if ((*env)->ExceptionCheck(env) || !urlObj) {
            errorMsg = ch_android_take_exception_message(env).bytes;
            break;
        }
        jobject conn = (*env)->CallObjectMethod(env, urlObj, g_http.mUrlOpenConnection);
        if ((*env)->ExceptionCheck(env) || !conn || !(*env)->IsInstanceOf(env, conn, g_http.clsHttpURLConnection)) {
            errorMsg = ch_android_take_exception_message(env).bytes;
            if (!errorMsg) errorMsg = strdup("Unsupported URL protocol");
            break;
        }

        connGlobal = (*env)->NewGlobalRef(env, conn);
        pthread_mutex_lock(&task->connMutex);
        int wasCancelled = atomic_load_explicit(&task->cancelled, memory_order_acquire);
        if (!wasCancelled) task->connGlobal = connGlobal;
        pthread_mutex_unlock(&task->connMutex);
        if (wasCancelled) {
            (*env)->CallVoidMethod(env, conn, g_http.mConnDisconnect);
            ch_android_clear_exception(env);
            errorMsg = strdup("cancelled");
            break;
        }

        (*env)->CallVoidMethod(env, conn, g_http.mConnSetFollowRedirects, JNI_TRUE);
        ch_android_clear_exception(env);

        jstring jmethod = ch_android_jstring_from_cstr(env, task->method);
        (*env)->CallVoidMethod(env, conn, g_http.mConnSetMethod, jmethod);
        if ((*env)->ExceptionCheck(env)) {
            errorMsg = ch_android_take_exception_message(env).bytes;
            break;
        }

        for (size_t i = 0; i < task->headerCount; i++) {
            jstring k = ch_android_jstring_from_cstr(env, task->headers[i * 2]);
            jstring v = ch_android_jstring_from_cstr(env, task->headers[i * 2 + 1]);
            if (k && v) {
                (*env)->CallVoidMethod(env, conn, g_http.mConnSetReqProp, k, v);
                ch_android_clear_exception(env);
            }
            (*env)->DeleteLocalRef(env, k);
            (*env)->DeleteLocalRef(env, v);
        }

        if (task->hasBody) {
            (*env)->CallVoidMethod(env, conn, g_http.mConnSetDoOutput, JNI_TRUE);
            jobject os = (*env)->CallObjectMethod(env, conn, g_http.mConnGetOutputStream);
            if ((*env)->ExceptionCheck(env) || !os) {
                errorMsg = ch_android_take_exception_message(env).bytes;
                break;
            }
            if (task->bodyLength > 0 && task->body != NULL) {
                jbyteArray jbody = (*env)->NewByteArray(env, (jsize)task->bodyLength);
                if (!jbody) {
                    errorMsg = strdup("Out of memory");
                    break;
                }
                (*env)->SetByteArrayRegion(env, jbody, 0, (jsize)task->bodyLength, (const jbyte *)task->body);
                (*env)->CallVoidMethod(env, os, g_http.mOutWrite, jbody, 0, (jint)task->bodyLength);
                (*env)->DeleteLocalRef(env, jbody);
            }
            if (!(*env)->ExceptionCheck(env)) {
                (*env)->CallVoidMethod(env, os, g_http.mOutFlush);
            }
            if ((*env)->ExceptionCheck(env)) {
                errorMsg = ch_android_take_exception_message(env).bytes;
                (*env)->CallVoidMethod(env, os, g_http.mOutClose);
                ch_android_clear_exception(env);
                break;
            }
            (*env)->CallVoidMethod(env, os, g_http.mOutClose);
            ch_android_clear_exception(env);
        }

        jint status = (*env)->CallIntMethod(env, conn, g_http.mConnGetResponseCode);
        if ((*env)->ExceptionCheck(env)) {
            errorMsg = ch_android_take_exception_message(env).bytes;
            break;
        }

        /* Collect final URL and response headers */
        jobject finalUrlObj = (*env)->CallObjectMethod(env, conn, g_http.mConnGetURL);
        jstring finalUrlStr = (!ch_android_clear_exception(env) && finalUrlObj)
            ? (jstring)(*env)->CallObjectMethod(env, finalUrlObj, g_http.mUrlToString) : NULL;
        ChAndroidText finalUrl = (!ch_android_clear_exception(env) && finalUrlStr)
            ? ch_android_text_from_jstring(env, finalUrlStr) : (ChAndroidText){ NULL, 0 };

        size_t hCap = 16, hCount = 0;
        char **hPairs = (char **)malloc(hCap * 2 * sizeof(char *));
        if (!hPairs) abort();
        for (jint idx = 0; ; idx++) {
            jstring hVal = (jstring)(*env)->CallObjectMethod(env, conn, g_http.mConnGetHeaderField, idx);
            jstring hKey = (jstring)(*env)->CallObjectMethod(env, conn, g_http.mConnGetHeaderFieldKey, idx);
            if (ch_android_clear_exception(env)) break;
            if (hVal == NULL && hKey == NULL) break;
            if (hKey != NULL && hVal != NULL) {
                ChAndroidText tk = ch_android_text_from_jstring(env, hKey);
                ChAndroidText tv = ch_android_text_from_jstring(env, hVal);
                if (tk.bytes && tv.bytes) {
                    if (hCount == hCap) {
                        hCap *= 2;
                        hPairs = (char **)realloc(hPairs, hCap * 2 * sizeof(char *));
                        if (!hPairs) abort();
                    }
                    hPairs[hCount * 2] = tk.bytes;
                    hPairs[hCount * 2 + 1] = tv.bytes;
                    hCount++;
                } else {
                    free(tk.bytes);
                    free(tv.bytes);
                }
            }
            (*env)->DeleteLocalRef(env, hVal);
            (*env)->DeleteLocalRef(env, hKey);
        }

        ChAndroidHttpResponse resp = {
            .status = (int32_t)status,
            .url = finalUrl.bytes,
            .headers = (const char *const *)hPairs,
            .headerCount = hCount,
        };
        task->onResponse(&resp, task->context);
        free(finalUrl.bytes);
        for (size_t i = 0; i < hCount * 2; i++) free(hPairs[i]);
        free(hPairs);

        /* Stream body from inputStream (status < 400) or errorStream (>= 400) */
        jobject stream = NULL;
        if (status >= 400) {
            stream = (*env)->CallObjectMethod(env, conn, g_http.mConnGetErrorStream);
            ch_android_clear_exception(env);
        } else {
            stream = (*env)->CallObjectMethod(env, conn, g_http.mConnGetInputStream);
            if ((*env)->ExceptionCheck(env)) {
                ch_android_clear_exception(env);
                stream = (*env)->CallObjectMethod(env, conn, g_http.mConnGetErrorStream);
                ch_android_clear_exception(env);
            }
        }
        if (stream != NULL) {
            enum { CHUNK = 16384 };
            jbyteArray jbuf = (*env)->NewByteArray(env, CHUNK);
            uint8_t cbuf[CHUNK];
            if (jbuf != NULL) {
                while (!atomic_load_explicit(&task->cancelled, memory_order_acquire)) {
                    jint n = (*env)->CallIntMethod(env, stream, g_http.mInRead, jbuf);
                    if ((*env)->ExceptionCheck(env)) {
                        errorMsg = ch_android_take_exception_message(env).bytes;
                        break;
                    }
                    if (n <= 0) break;
                    (*env)->GetByteArrayRegion(env, jbuf, 0, n, (jbyte *)cbuf);
                    task->onData(cbuf, (size_t)n, task->context);
                }
                (*env)->DeleteLocalRef(env, jbuf);
            }
            (*env)->CallVoidMethod(env, stream, g_http.mInClose);
            ch_android_clear_exception(env);
        }
        if (atomic_load_explicit(&task->cancelled, memory_order_acquire) && errorMsg == NULL) {
            errorMsg = strdup("cancelled");
        }
    } while (0);

    pthread_mutex_lock(&task->connMutex);
    jobject toClean = task->connGlobal;
    task->connGlobal = NULL;
    pthread_mutex_unlock(&task->connMutex);
    if (toClean != NULL) {
        (*env)->CallVoidMethod(env, toClean, g_http.mConnDisconnect);
        ch_android_clear_exception(env);
        (*env)->DeleteGlobalRef(env, toClean);
    } else if (connGlobal != NULL) {
        (*env)->DeleteGlobalRef(env, connGlobal);
    }

    task->onEnd(errorMsg, task->context);
    free(errorMsg);
    if (task->onCleanup) task->onCleanup(task->context);

    (*env)->PopLocalFrame(env, NULL);
    ch_http_task_unref(task);
}

void *ch_android_http_start(const ChAndroidHttpRequest *request, ChAndroidHttpOnResponse onResponse,
                            ChAndroidHttpOnData onData, ChAndroidHttpOnEnd onEnd, ChAndroidHttpOnCleanup onCleanup,
                            void *context) {
    if (!request || !request->url || !request->url[0]) return NULL;
    ChAndroidHttpTask *task = (ChAndroidHttpTask *)calloc(1, sizeof(ChAndroidHttpTask));
    if (!task) abort();
    task->base.destroy = ch_http_task_destroy;
    atomic_init(&task->refCount, 2); /* 1 for caller handle, 1 for worker thread */
    atomic_init(&task->cancelled, 0);
    pthread_mutex_init(&task->connMutex, NULL);
    task->url = strdup(request->url);
    task->method = strdup((request->method && request->method[0]) ? request->method : "GET");
    task->headerCount = request->headerCount;
    if (request->headerCount > 0 && request->headers != NULL) {
        task->headers = (char **)calloc(request->headerCount * 2, sizeof(char *));
        if (!task->headers) abort();
        for (size_t i = 0; i < request->headerCount * 2; i++) {
            task->headers[i] = strdup(request->headers[i] ? request->headers[i] : "");
        }
    }
    task->hasBody = request->hasBody;
    task->bodyLength = request->bodyLength;
    if (request->hasBody && request->bodyLength > 0 && request->body != NULL) {
        task->body = (uint8_t *)malloc(request->bodyLength);
        if (!task->body) abort();
        memcpy(task->body, request->body, request->bodyLength);
    }
    task->onResponse = onResponse;
    task->onData = onData;
    task->onEnd = onEnd;
    task->onCleanup = onCleanup;
    task->context = context;

    if (ch_thread_start(0, "chamois.fetch", ch_android_http_worker, task) == 0) {
        atomic_store_explicit(&task->refCount, 1, memory_order_relaxed);
        ch_http_task_unref(task);
        return NULL;
    }
    return task;
}

void ch_android_http_cancel(void *taskPtr) {
    ChAndroidHttpTask *task = (ChAndroidHttpTask *)taskPtr;
    if (!task) return;
    atomic_store_explicit(&task->cancelled, 1, memory_order_release);
    JNIEnv *env = ch_android_jni_env();
    if (env != NULL && g_http.ready && g_http.mConnDisconnect) {
        pthread_mutex_lock(&task->connMutex);
        jobject conn = task->connGlobal ? (*env)->NewLocalRef(env, task->connGlobal) : NULL;
        pthread_mutex_unlock(&task->connMutex);
        if (conn != NULL) {
            (*env)->CallVoidMethod(env, conn, g_http.mConnDisconnect);
            ch_android_clear_exception(env);
            (*env)->DeleteLocalRef(env, conn);
        }
    }
}

#endif /* __ANDROID__ */
