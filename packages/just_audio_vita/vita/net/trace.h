// A trace that survives a sudden power-off. The app log is one long-open file,
// and after a hard power-off its length may never have reached the card (it
// read 0 bytes). This opens, appends, closes (and for the marked events syncs
// the card) every time, and notes the battery: a worn battery can cut out
// under load while it still reads 50%.
#ifndef JAV_TRACE_H
#define JAV_TRACE_H
#include <psp2/io/fcntl.h>
#include <psp2/kernel/processmgr.h>
#include <psp2/power.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define JAV_TRACE_FILE "ux0:data/flutter-vita/just_audio_trace.txt"

static inline void jav_trace_v(int sync, const char* fmt, va_list ap) {
  static int started = 0;
  char line[256];
  int n = snprintf(line, sizeof line, "%llu ms bat %d%% %dmV%s | ",
                   (unsigned long long)(sceKernelGetProcessTimeWide() / 1000ULL), scePowerGetBatteryLifePercent(),
                   scePowerGetBatteryVolt(), scePowerIsBatteryCharging() ? " chg" : "");
  if (n < 0 || n >= (int)sizeof line) return;
  vsnprintf(line + n, sizeof line - (size_t)n - 2, fmt, ap);
  size_t len = strlen(line);
  line[len++] = '\n';
  // The first line of a run starts a fresh file; it stays small after that.
  const int flags = SCE_O_WRONLY | SCE_O_CREAT | (started ? SCE_O_APPEND : SCE_O_TRUNC);
  const SceUID fd = sceIoOpen(JAV_TRACE_FILE, flags, 0777);
  if (fd < 0) return;
  started = 1;
  sceIoWrite(fd, line, (SceSize)len);
  sceIoClose(fd);
  if (sync) sceIoSync("ux0:", 0);
}

// sync != 0 for the rare events that matter most (open, release, switch).
static inline void jav_trace(int sync, const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  jav_trace_v(sync, fmt, ap);
  va_end(ap);
}
#endif
