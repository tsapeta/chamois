#include "ChamoisSync.h"

#include <stdatomic.h>
#include <stdlib.h>

#if defined(__APPLE__)
#include <os/lock.h>
#include <pthread.h>
#elif defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif

struct ChReentrantLock {
#if defined(__APPLE__)
    os_unfair_lock lock;
#elif defined(_WIN32)
    SRWLOCK lock;
#else
    pthread_mutex_t lock;
#endif
    _Atomic uintptr_t owner;
    uint32_t depth;
};

uintptr_t ch_current_thread_id(void) {
#if defined(_WIN32)
    return (uintptr_t)GetCurrentThreadId();
#else
    return (uintptr_t)pthread_self();
#endif
}

ChReentrantLock *ch_reentrant_lock_create(void) {
    ChReentrantLock *l = (ChReentrantLock *)malloc(sizeof(ChReentrantLock));
    if (!l) return NULL;
#if defined(__APPLE__)
    l->lock = OS_UNFAIR_LOCK_INIT;
#elif defined(_WIN32)
    InitializeSRWLock(&l->lock);
#else
    pthread_mutex_init(&l->lock, NULL);
#endif
    atomic_init(&l->owner, (uintptr_t)0);
    l->depth = 0u;
    return l;
}

void ch_reentrant_lock_destroy(ChReentrantLock *l) {
    if (!l) return;
#if !defined(__APPLE__) && !defined(_WIN32)
    pthread_mutex_destroy(&l->lock);
#endif
    free(l);
}

void ch_reentrant_lock(ChReentrantLock *l) {
    uintptr_t self = ch_current_thread_id();
    if (__builtin_expect(atomic_load_explicit(&l->owner, memory_order_relaxed) == self, 0)) {
        l->depth += 1u;
        return;
    }
#if defined(__APPLE__)
    os_unfair_lock_lock(&l->lock);
#elif defined(_WIN32)
    AcquireSRWLockExclusive(&l->lock);
#else
    pthread_mutex_lock(&l->lock);
#endif
    atomic_store_explicit(&l->owner, self, memory_order_relaxed);
    l->depth = 1u;
}

void ch_reentrant_unlock(ChReentrantLock *l) {
    if (__builtin_expect(--l->depth == 0u, 1)) {
        atomic_store_explicit(&l->owner, (uintptr_t)0, memory_order_relaxed);
#if defined(__APPLE__)
        os_unfair_lock_unlock(&l->lock);
#elif defined(_WIN32)
        ReleaseSRWLockExclusive(&l->lock);
#else
        pthread_mutex_unlock(&l->lock);
#endif
    }
}

/* Seq-cst atomic ops (op: 0=add, 1=sub, 2=and, 3=or, 4=xor, 5=xchg) */
#define CH_DEF_ATOMIC_OPS(SUFFIX, T) \
    T ch_atomic_load_##SUFFIX(const void *p) { \
        return __atomic_load_n((const T *)p, __ATOMIC_SEQ_CST); \
    } \
    void ch_atomic_store_##SUFFIX(void *p, T v) { \
        __atomic_store_n((T *)p, v, __ATOMIC_SEQ_CST); \
    } \
    T ch_atomic_rmw_##SUFFIX(void *p, int32_t op, T v) { \
        T *tp = (T *)p; \
        switch (op) { \
        case 0: return __atomic_fetch_add(tp, v, __ATOMIC_SEQ_CST); \
        case 1: return __atomic_fetch_sub(tp, v, __ATOMIC_SEQ_CST); \
        case 2: return __atomic_fetch_and(tp, v, __ATOMIC_SEQ_CST); \
        case 3: return __atomic_fetch_or(tp, v, __ATOMIC_SEQ_CST); \
        case 4: return __atomic_fetch_xor(tp, v, __ATOMIC_SEQ_CST); \
        default: return __atomic_exchange_n(tp, v, __ATOMIC_SEQ_CST); \
        } \
    } \
    T ch_atomic_cmpxchg_##SUFFIX(void *p, T expected, T replacement) { \
        T exp = expected; \
        __atomic_compare_exchange_n((T *)p, &exp, replacement, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); \
        return exp; \
    }

CH_DEF_ATOMIC_OPS(u8, uint8_t)
CH_DEF_ATOMIC_OPS(u16, uint16_t)
CH_DEF_ATOMIC_OPS(u32, uint32_t)
CH_DEF_ATOMIC_OPS(u64, uint64_t)

void ch_atomic_pause(void) {
#if defined(_WIN32)
    YieldProcessor();
#elif defined(__aarch64__) || defined(__arm64__)
    __asm__ __volatile__("yield" ::: "memory");
#elif defined(__x86_64__) || defined(__i386__)
    __asm__ __volatile__("pause" ::: "memory");
#else
    atomic_thread_fence(memory_order_seq_cst);
#endif
}
