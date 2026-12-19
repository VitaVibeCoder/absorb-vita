// mbedTLS asks the platform for entropy; the Vita kernel has an RNG.
#include <psp2/kernel/rng.h>
#include <stddef.h>

int mbedtls_hardware_poll(void* data, unsigned char* output, size_t len, size_t* olen) {
  (void)data;
  size_t done = 0;
  while (done < len) {
    size_t n = len - done > 64 ? 64 : len - done;  // the call's limit
    if (sceKernelGetRandomNumber(output + done, (SceSize)n) < 0) return -1;
    done += n;
  }
  *olen = len;
  return 0;
}
