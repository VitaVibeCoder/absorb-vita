// Big buffers (the stream ring, the index cache) come from the kernel, not the
// C heap: that heap is nearly full once the engine is running, and a 2 MB
// malloc there takes room the Dart runtime needs.
#ifndef JAV_VMEM_H
#define JAV_VMEM_H
#include <psp2/kernel/sysmem.h>
#include <stddef.h>

#include "trace.h"

typedef struct {
  SceUID id;
  void* p;
} VMem;

static inline void* vmem_alloc(VMem* m, size_t size) {
  m->id = -1;
  m->p = NULL;
  const size_t rounded = (size + 0xFFF) & ~(size_t)0xFFF;
  const SceUID id = sceKernelAllocMemBlock("jav-buf", SCE_KERNEL_MEMBLOCK_TYPE_USER_RW, (SceSize)rounded, NULL);
  if (id < 0) return NULL;
  void* base = NULL;
  if (sceKernelGetMemBlockBase(id, &base) < 0 || !base) {
    sceKernelFreeMemBlock(id);
    return NULL;
  }
  m->id = id;
  m->p = base;
  jav_trace(1, "memblock +%u KB uid=%x", (unsigned)(rounded >> 10), (unsigned)id);
  return base;
}

static inline void vmem_free(VMem* m) {
  if (m->id >= 0) {
    jav_trace(1, "memblock free uid=%x", (unsigned)m->id);
    sceKernelFreeMemBlock(m->id);
  }
  m->id = -1;
  m->p = NULL;
}
#endif
