// Screen brightness for Absorb Vita's automatic dim.
//
// sceAVConfigSetDisplayBrightness takes 21..65536 (0 turns the panel off).
// The user's preferred system brightness lives in the registry key
// /CONFIG/DISPLAY brightness; dimming only changes the runtime brightness and
// the app restores that registry value on wake.
#include <fvita_plugin.h>

#include <psp2/avconfig.h>
#include <psp2/registrymgr.h>

#include <stdio.h>
#include <string.h>

static int handle(const char* method, const char* body, size_t len, char* out, size_t cap) {
  if (strcmp(method, "state") == 0) {
    int max = 65536;
    int r = sceAVConfigGetDisplayMaxBrightness(&max);
    if (r < 0) {
      return fvita_reply_err(out, cap, "avconfig", "sceAVConfigGetDisplayMaxBrightness", r);
    }
    if (max <= 0) max = 65536;
    int current = max;
    const int reg = sceRegMgrGetKeyInt("/CONFIG/DISPLAY", "brightness", &current);
    if (reg < 0 || current < 21 || current > 65536) current = max;
    return fvita_reply_ok(out, cap, "{\"max\":%d,\"current\":%d}", max, current);
  }
  if (strcmp(method, "set") == 0) {
    int b = fvita_json_int(body, len, "brightness", -1);
    if (b < 0 || b > 65536) {
      return fvita_reply_err(out, cap, "args", "brightness out of range", 0);
    }
    if (b > 0 && b < 21) b = 21;
    const int r = sceAVConfigSetDisplayBrightness(b);
    if (r < 0) {
      return fvita_reply_err(out, cap, "avconfig", "sceAVConfigSetDisplayBrightness", r);
    }
    return fvita_reply_ok(out, cap, "{\"brightness\":%d}", b);
  }
  return fvita_reply_err(out, cap, "unknown", method, 0);
}

__attribute__((constructor)) static void reg(void) {
  fvita_channel_register("vita/screen", handle);
}
