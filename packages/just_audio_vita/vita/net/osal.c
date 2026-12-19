#include "osal.h"

static int tramp(SceSize args, void* argp) {
  (void)args;
  Thread* t = *(Thread**)argp;
  t->fn(t->arg);
  return 0;
}

bool thread_start(Thread* t, void* (*fn)(void*), void* arg, int stack_kb, int prio) {
  t->fn = fn;
  t->arg = arg;
  t->ok = false;
  // Lower number runs first; the UI threads sit at 0xA0.
  const int level = prio < 0 ? 0xB0 : 0x90;
  t->id = sceKernelCreateThread("jav-net", tramp, level, (SceSize)stack_kb * 1024, 0, 0, NULL);
  if (t->id < 0) return false;
  if (sceKernelStartThread(t->id, sizeof t, &t) < 0) {
    sceKernelDeleteThread(t->id);
    return false;
  }
  t->ok = true;
  return true;
}

void thread_join(Thread* t) {
  if (!t->ok) return;
  sceKernelWaitThreadEnd(t->id, NULL, NULL);
  sceKernelDeleteThread(t->id);
  t->ok = false;
}
