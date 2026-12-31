/*
 * Chamois Concurrency Primitives (ChamoisSync.h)
 *
 * Low-level, allocation-free re-entrant lock and thread-identity helpers
 * backing opt-in JSVMConfiguration thread-safety modes.
 */

#ifndef CHAMOIS_SYNC_H
#define CHAMOIS_SYNC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ChReentrantLock ChReentrantLock;

uintptr_t ch_current_thread_id(void);
ChReentrantLock *ch_reentrant_lock_create(void);
void ch_reentrant_lock_destroy(ChReentrantLock *l);
void ch_reentrant_lock(ChReentrantLock *l);
void ch_reentrant_unlock(ChReentrantLock *l);

/* A lock with a condition: a thread that holds it can wait until a different thread calls ch_condition_broadcast. */
typedef struct ChCondition ChCondition;
ChCondition *ch_condition_create(void);
void ch_condition_destroy(ChCondition *c);
void ch_condition_lock(ChCondition *c);
void ch_condition_unlock(ChCondition *c);
/* Waits without the lock. Returns 0 when `timeoutNs` is over. UINT64_MAX waits without a limit. It can return 1 too early. */
int ch_condition_wait(ChCondition *c, uint64_t timeoutNs);
void ch_condition_signal(ChCondition *c);
void ch_condition_broadcast(ChCondition *c);

/* Seq-cst atomic primitives backing ECMAScript Atomics */
uint8_t  ch_atomic_load_u8(const void *p);
uint16_t ch_atomic_load_u16(const void *p);
uint32_t ch_atomic_load_u32(const void *p);
uint64_t ch_atomic_load_u64(const void *p);

void ch_atomic_store_u8(void *p, uint8_t v);
void ch_atomic_store_u16(void *p, uint16_t v);
void ch_atomic_store_u32(void *p, uint32_t v);
void ch_atomic_store_u64(void *p, uint64_t v);

uint8_t  ch_atomic_rmw_u8(void *p, int32_t op, uint8_t v);
uint16_t ch_atomic_rmw_u16(void *p, int32_t op, uint16_t v);
uint32_t ch_atomic_rmw_u32(void *p, int32_t op, uint32_t v);
uint64_t ch_atomic_rmw_u64(void *p, int32_t op, uint64_t v);

uint8_t  ch_atomic_cmpxchg_u8(void *p, uint8_t expected, uint8_t replacement);
uint16_t ch_atomic_cmpxchg_u16(void *p, uint16_t expected, uint16_t replacement);
uint32_t ch_atomic_cmpxchg_u32(void *p, uint32_t expected, uint32_t replacement);
uint64_t ch_atomic_cmpxchg_u64(void *p, uint64_t expected, uint64_t replacement);

void ch_atomic_pause(void);

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_SYNC_H */
