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

#ifdef __cplusplus
}
#endif

#endif /* CHAMOIS_SYNC_H */
