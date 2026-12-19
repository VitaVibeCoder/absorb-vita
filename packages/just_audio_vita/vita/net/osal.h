// The few threading and time helpers ABSvita's streaming code uses, on the
// Vita kernel's own primitives. A condition "wait" is a short sleep: callers
// re-check their condition in a loop, so waking early costs nothing.
#ifndef JAV_OSAL_H
#define JAV_OSAL_H
#include <psp2/kernel/processmgr.h>
#include <psp2/kernel/threadmgr.h>
#include <stdbool.h>
#include <stdint.h>

typedef SceUID Mutex;
typedef int Cond;

static inline void mutex_init(Mutex* m) { *m = sceKernelCreateMutex("jav-net", 0, 0, NULL); }
static inline void mutex_lock(Mutex* m) { sceKernelLockMutex(*m, 1, NULL); }
static inline void mutex_unlock(Mutex* m) { sceKernelUnlockMutex(*m, 1); }
static inline void mutex_destroy(Mutex* m) { sceKernelDeleteMutex(*m); }
static inline void cond_init(Cond* c) { *c = 0; }
static inline void cond_broadcast(Cond* c) { (void)c; }
static inline void cond_destroy(Cond* c) { (void)c; }
static inline void cond_wait_ms(Cond* c, Mutex* m, int ms) {
  (void)c;
  mutex_unlock(m);
  sceKernelDelayThread((ms < 8 ? ms : 8) * 1000);
  mutex_lock(m);
}

static inline uint64_t now_ms(void) { return sceKernelGetProcessTimeWide() / 1000ULL; }
static inline void sleep_ms(int ms) { sceKernelDelayThread((SceUInt)ms * 1000); }

typedef struct Thread {
  SceUID id;
  bool ok;
  void* (*fn)(void*);
  void* arg;
} Thread;
// prio < 0: below the UI (background work); 0: just above it.
bool thread_start(Thread* t, void* (*fn)(void*), void* arg, int stack_kb, int prio);
void thread_join(Thread* t);

#endif
