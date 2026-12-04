#include "ChamoisSync.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>

#ifdef __APPLE__
#include <os/lock.h>
#endif

struct ChReentrantLock {
#ifdef __APPLE__
    os_unfair_lock lock;
#else
    pthread_mutex_t lock;
#endif
    _Atomic uintptr_t owner;
    uint32_t depth;
};

uintptr_t ch_current_thread_id(void) {
    return (uintptr_t)pthread_self();
}

ChReentrantLock *ch_reentrant_lock_create(void) {
    ChReentrantLock *l = (ChReentrantLock *)malloc(sizeof(ChReentrantLock));
    if (!l) return NULL;
#ifdef __APPLE__
    l->lock = OS_UNFAIR_LOCK_INIT;
#else
    pthread_mutex_init(&l->lock, NULL);
#endif
    atomic_init(&l->owner, (uintptr_t)0);
    l->depth = 0u;
    return l;
}

void ch_reentrant_lock_destroy(ChReentrantLock *l) {
    if (!l) return;
#ifndef __APPLE__
    pthread_mutex_destroy(&l->lock);
#endif
    free(l);
}

void ch_reentrant_lock(ChReentrantLock *l) {
    uintptr_t self = (uintptr_t)pthread_self();
    if (__builtin_expect(atomic_load_explicit(&l->owner, memory_order_relaxed) == self, 0)) {
        l->depth += 1u;
        return;
    }
#ifdef __APPLE__
    os_unfair_lock_lock(&l->lock);
#else
    pthread_mutex_lock(&l->lock);
#endif
    atomic_store_explicit(&l->owner, self, memory_order_relaxed);
    l->depth = 1u;
}

void ch_reentrant_unlock(ChReentrantLock *l) {
    if (__builtin_expect(--l->depth == 0u, 1)) {
        atomic_store_explicit(&l->owner, (uintptr_t)0, memory_order_relaxed);
#ifdef __APPLE__
        os_unfair_lock_unlock(&l->lock);
#else
        pthread_mutex_unlock(&l->lock);
#endif
    }
}
