// just_audio on the Vita: the C half.
//
// A player is a thread. It decodes in software (MP3 with minimp3, AAC in
// MP4/M4A/M4B with Helix AAC), changes speed with Sonic, and writes
// 1024-frame grains to a BGM sceAudioOut port opened at the track's own
// sample rate and channel count, the way ABSvita does. Nothing here uses the
// console's sceAvPlayer or sceAudiodec.
//
// The file may still be filling: Dart streams it in byte ranges and tells this
// side which ranges are there (`ranges`). A read of anything else waits, and
// `poll` says where (`stall`, `want`), so Dart knows what to fetch next.
#include <fvita_plugin.h>

#include <psp2/audioout.h>
#include <psp2/io/fcntl.h>
#include <psp2/kernel/processmgr.h>
#include <psp2/kernel/threadmgr.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "soft.h"
#include "sonic/sonic.h"

enum { kPlayers = 6, kOutFrames = 1024 };
enum { kIdle, kPrepared, kPlaying, kPaused, kCompleted };
enum { kCmdNone, kCmdPlay, kCmdPause, kCmdSeek, kCmdRelease, kCmdQuit };

typedef struct Player {
  char id[40];
  SceUID thread;
  volatile int alive;
  volatile int state;
  volatile int cmd;
  volatile int cmd_arg;

  char path[256];
  SceUID fd;
  Reader reader;
  Soft* soft;
  double dur;  // seconds; 0 if unknown

  // Streaming: only byte ranges listed here may be read; other reads wait.
  int streaming;
  int64_t total;
  int64_t rs[24], re[24];
  int nr;
  volatile int64_t want, rd;
  volatile int stalled, closing;

  // Output.
  int port, port_rate, port_ch;
  volatile float volume, speed;
  volatile int gain_dirty;
  sonicStream son;
  float son_speed;
  double anchor_t;    // source time of the first output frame since the anchor
  double out_frames;  // output frames since the anchor
  volatile double pos_s;
  int16_t dec[SOFT_MAX_FRAMES * 2];
  int dec_frames, dec_pos, dec_ch, dec_rate;
  int16_t out[kOutFrames * 2];
  int end_of_media, flushed;
  int bad_frames;

  volatile unsigned ev_prepared, ev_complete, ev_seek;
  volatile int err;
  char err_what[64];
} Player;

static Player g_players[kPlayers];
static SceUID g_lock = -1;
static SceUID g_rlock = -1;

static void lock(void) {
  if (g_lock >= 0) sceKernelLockMutex(g_lock, 1, NULL);
}
static void unlock(void) {
  if (g_lock >= 0) sceKernelUnlockMutex(g_lock, 1);
}
static void r_lock(void) {
  if (g_rlock >= 0) sceKernelLockMutex(g_rlock, 1, NULL);
}
static void r_unlock(void) {
  if (g_rlock >= 0) sceKernelUnlockMutex(g_rlock, 1);
}

static Player* find(const char* id) {
  for (int i = 0; i < kPlayers; i++) {
    if (g_players[i].id[0] && strcmp(g_players[i].id, id) == 0) return &g_players[i];
  }
  return NULL;
}

// ---- which bytes of the file are there ---------------------------------------

static void ranges_clear(Player* p) {
  r_lock();
  p->nr = 0;
  r_unlock();
}
static void ranges_add(Player* p, int64_t s, int64_t e) {
  if (e <= s) return;
  r_lock();
  for (int i = 0; i < p->nr;) {
    if (p->re[i] < s || p->rs[i] > e) {
      i++;
      continue;
    }
    if (p->rs[i] < s) s = p->rs[i];  // overlap or touch: merge
    if (p->re[i] > e) e = p->re[i];
    for (int j = i + 1; j < p->nr; j++) {
      p->rs[j - 1] = p->rs[j];
      p->re[j - 1] = p->re[j];
    }
    p->nr--;
  }
  if (p->nr == 24) {  // full: forget the oldest; Dart re-sends what a stall asks for
    for (int j = 1; j < p->nr; j++) {
      p->rs[j - 1] = p->rs[j];
      p->re[j - 1] = p->re[j];
    }
    p->nr--;
  }
  p->rs[p->nr] = s;
  p->re[p->nr] = e;
  p->nr++;
  r_unlock();
}
// The end of the ready range that holds `off`, or `off` itself if none does.
static int64_t ranges_end(Player* p, int64_t off) {
  int64_t e = off;
  r_lock();
  for (int i = 0; i < p->nr; i++) {
    if (p->rs[i] <= off && p->re[i] > off) {
      e = p->re[i];
      break;
    }
  }
  r_unlock();
  return e;
}

// Waits until n bytes at `off` are in the file and returns how many may be
// read (0 at the end of the file); -1 when the wait was cut short: the player
// is closing, a command is waiting, or 120 s passed.
static int64_t gate_read(Player* p, int64_t off, int64_t n) {
  if (!p->streaming) return n;
  if (off >= p->total) return 0;
  if (off + n > p->total) n = p->total - off;
  const uint64_t t0 = sceKernelGetProcessTimeWide();
  for (;;) {
    const int64_t e = ranges_end(p, off);
    if (e - off >= n) {
      p->stalled = 0;
      p->rd = off + n;
      return n;
    }
    p->want = e;  // the first byte that is not there
    p->stalled = 1;
    if (!p->alive || p->closing || p->cmd != kCmdNone) {
      p->stalled = 0;
      return -1;
    }
    if (sceKernelGetProcessTimeWide() - t0 > 120ULL * 1000000ULL) {
      p->stalled = 0;
      fvita_log("just_audio_vita", "%s: stream stalled 120 s at byte %lld", p->id, (long long)off);
      return -1;
    }
    sceKernelDelayThread(20000);
  }
}

// The Reader the decoders read through.
static int file_read(void* ctx, uint64_t off, void* buf, uint32_t n) {
  Player* p = ctx;
  if (p->fd < 0) return -1;
  const int64_t ok = gate_read(p, (int64_t)off, n);
  if (ok < 0) return -3;  // interrupted: the decoder retries
  if (ok == 0) return 0;
  const int got = sceIoPread(p->fd, buf, (SceSize)ok, (SceOff)off);
  return got < 0 ? -1 : got;
}

// ---- output -------------------------------------------------------------------

static void apply_gain(Player* p) {
  if (p->port < 0) return;
  const float v = p->volume < 0 ? 0 : p->volume > 1 ? 1 : p->volume;
  int vol[2] = {(int)(SCE_AUDIO_OUT_MAX_VOL * v), (int)(SCE_AUDIO_OUT_MAX_VOL * v)};
  sceAudioOutSetVolume(p->port, SCE_AUDIO_VOLUME_FLAG_L_CH | SCE_AUDIO_VOLUME_FLAG_R_CH, vol);
  p->gain_dirty = 0;
}

static void close_port(Player* p) {
  if (p->port < 0) return;
  sceAudioOutOutput(p->port, NULL);  // drain
  sceAudioOutReleasePort(p->port);
  p->port = -1;
}

static int open_port(Player* p, int rate, int ch) {
  close_port(p);
  p->port = sceAudioOutOpenPort(SCE_AUDIO_OUT_PORT_TYPE_BGM, kOutFrames, rate,
                                ch == 1 ? SCE_AUDIO_OUT_MODE_MONO : SCE_AUDIO_OUT_MODE_STEREO);
  if (p->port < 0) {
    p->err = p->port;
    snprintf(p->err_what, sizeof p->err_what, "sceAudioOutOpenPort %d Hz x%d", rate, ch);
    fvita_log("just_audio_vita", "%s: %s 0x%08X", p->id, p->err_what, (unsigned)p->port);
    p->port = -1;
    return -1;
  }
  p->port_rate = rate;
  p->port_ch = ch;
  p->gain_dirty = 1;
  fvita_log("just_audio_vita", "%s: audio out %d Hz x%d", p->id, rate, ch);
  return 0;
}

// ---- speed (Sonic) and the decode/produce loop --------------------------------

static void reanchor(Player* p) {
  if (p->port_rate) p->anchor_t += p->out_frames * p->son_speed / p->port_rate;
  p->out_frames = 0;
}

static void ensure_sonic(Player* p) {
  const float sp = p->speed;
  if (sp > 0.99f && sp < 1.01f) {
    if (p->son) {
      reanchor(p);
      sonicDestroyStream(p->son);
      p->son = NULL;
    }
    p->son_speed = 1.0f;
    return;
  }
  if (!p->son || p->son_speed != sp) {
    reanchor(p);
    if (!p->son) p->son = sonicCreateStream(p->port_rate, p->port_ch);
    if (p->son) sonicSetSpeed(p->son, sp);
    p->son_speed = p->son ? sp : 1.0f;
  }
}

static int port_rate_ok(int rate) {
  static const int ok[] = {8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000};
  for (unsigned i = 0; i < sizeof ok / sizeof ok[0]; i++) {
    if (ok[i] == rate) return 1;
  }
  return 0;
}

// More decoded PCM into p->dec. 1 ok; 0 nothing now (retry) or the end; <0 error.
static int pull_decoded(Player* p) {
  int ch = 0, rate = 0;
  int n = soft_read(p->soft, p->dec, SOFT_MAX_FRAMES, &ch, &rate);
  // A frame in a format the speakers cannot take (an AAC decoder that guessed
  // SBR from a bad frame reports twice the rate, say) is a glitch, not the end
  // of the book: drop it and carry on, and give up only if it keeps happening.
  int dropped = 0;
  while (n > 0 && (!port_rate_ok(rate) || ch < 1 || ch > 2)) {
    if (p->bad_frames++ % 100 == 0) {
      fvita_log("just_audio_vita", "%s: dropped frame at %d Hz x%d (%d so far)", p->id, rate, ch, p->bad_frames);
    }
    if (p->bad_frames > 2000 || ++dropped > 64) return -1;
    n = soft_read(p->soft, p->dec, SOFT_MAX_FRAMES, &ch, &rate);
  }
  if (n > 0) {
    p->bad_frames = 0;
    p->dec_frames = n;
    p->dec_pos = 0;
    p->dec_ch = ch;
    p->dec_rate = rate;
    return 1;
  }
  if (n == SOFT_EOF) {
    p->end_of_media = 1;
    return 0;
  }
  if (n == SOFT_IO || n == SOFT_INTERRUPTED) return 0;
  return n;
}

// Fills p->out with up to kOutFrames. Returns frames, or <0 on error.
static int produce(Player* p) {
  int frames = 0;
  int waits = 0;
  while (frames < kOutFrames) {
    if (p->son && p->port_rate) {
      const int k = sonicReadShortFromStream(p->son, p->out + frames * p->port_ch, kOutFrames - frames);
      if (k > 0) {
        frames += k;
        continue;
      }
    }
    if (p->dec_pos < p->dec_frames) {
      if (p->dec_ch != p->port_ch || p->dec_rate != p->port_rate) {
        if (frames > 0) break;  // finish this chunk in the old format first
        if (open_port(p, p->dec_rate, p->dec_ch) != 0) return -1;
        if (p->son) {
          sonicDestroyStream(p->son);
          p->son = NULL;
        }
        p->son_speed = 1.0f;
        p->out_frames = 0;
      }
      ensure_sonic(p);
      int n = p->dec_frames - p->dec_pos;
      if (p->son) {
        sonicWriteShortToStream(p->son, p->dec + p->dec_pos * p->port_ch, n);
        p->dec_pos = p->dec_frames;
      } else {
        if (n > kOutFrames - frames) n = kOutFrames - frames;
        memcpy(p->out + frames * p->port_ch, p->dec + p->dec_pos * p->port_ch, (size_t)n * (size_t)p->port_ch * 2);
        p->dec_pos += n;
        frames += n;
      }
      continue;
    }
    if (p->end_of_media) {
      if (p->son && !p->flushed) {
        sonicFlushStream(p->son);
        p->flushed = 1;
        continue;
      }
      break;
    }
    const int rc = pull_decoded(p);
    if (rc < 0) return rc;
    if (rc == 0 && !p->end_of_media) {
      // Waiting on bytes (or a command): give it a moment, but not for ever.
      if (p->cmd != kCmdNone || !p->alive || ++waits > 25) break;
      sceKernelDelayThread(4000);
    }
  }
  return frames;
}

static void finished(Player* p) {
  p->state = kCompleted;
  p->pos_s = p->dur;
  p->ev_complete++;
  close_port(p);
}

static void grain(Player* p) {
  const int n = produce(p);
  if (n < 0) {
    if (p->err == 0) {
      p->err = n;
      snprintf(p->err_what, sizeof p->err_what, "decode %d", n);
    }
    fvita_log("just_audio_vita", "%s: decode error %d", p->id, n);
    close_port(p);
    p->state = kPaused;
    return;
  }
  if (n == 0) {
    if (p->end_of_media && p->dec_pos >= p->dec_frames) finished(p);
    else sceKernelDelayThread(4000);
    return;
  }
  if (p->port < 0) return;
  if (n < kOutFrames) memset(p->out + n * p->port_ch, 0, (size_t)(kOutFrames - n) * (size_t)p->port_ch * 2);
  if (p->gain_dirty) apply_gain(p);
  sceAudioOutOutput(p->port, p->out);
  p->out_frames += n;
  p->pos_s = p->anchor_t + (p->port_rate ? p->out_frames * p->son_speed / p->port_rate : 0);
  if (p->end_of_media && p->dec_pos >= p->dec_frames && n < kOutFrames) finished(p);
}

// ---- commands ----------------------------------------------------------------------

static void reset_decode(Player* p, double t) {
  if (p->son) {
    sonicDestroyStream(p->son);
    p->son = NULL;
  }
  p->son_speed = 1.0f;
  p->dec_frames = p->dec_pos = 0;
  p->end_of_media = p->flushed = 0;
  p->anchor_t = t;
  p->out_frames = 0;
  p->pos_s = t;
}

static void release_source(Player* p) {
  close_port(p);
  if (p->son) {
    sonicDestroyStream(p->son);
    p->son = NULL;
  }
  soft_close(p->soft);
  p->soft = NULL;
  if (p->fd >= 0) sceIoClose(p->fd);
  p->fd = -1;
  p->dur = 0;
  p->pos_s = 0;
  p->dec_frames = p->dec_pos = 0;
  p->state = kIdle;
}

static void do_cmd(Player* p) {
  const int cmd = p->cmd;
  const int arg = p->cmd_arg;
  switch (cmd) {
    case kCmdPlay:
      if (p->soft) {
        if (p->state == kCompleted) {
          double actual = 0;
          soft_seek(p->soft, 0, &actual);
          reset_decode(p, actual);
        }
        p->state = kPlaying;
      }
      break;
    case kCmdPause:
      if (p->state == kPlaying) {
        p->state = kPaused;
        close_port(p);
      }
      break;
    case kCmdSeek:
      if (p->soft) {
        double actual = 0;
        const double t = (arg < 0 ? 0 : arg) / 1000.0;
        if (soft_seek(p->soft, t, &actual) == 0) reset_decode(p, actual);
        if (p->state == kCompleted) p->state = kPaused;
      }
      p->ev_seek++;
      break;
    case kCmdRelease:
    case kCmdQuit:
      release_source(p);
      if (cmd == kCmdQuit) p->alive = 0;
      break;
    default:
      break;
  }
  p->cmd = kCmdNone;
}

static int player_thread(SceSize args, void* argp) {
  (void)args;
  Player* p = *(Player**)argp;
  while (p->alive) {
    if (p->cmd != kCmdNone) do_cmd(p);
    if (p->state == kPlaying && p->soft) grain(p);
    else sceKernelDelayThread(4000);
  }
  return 0;
}

// Hands a command to the thread and waits for it to be taken, up to 2 s.
static void command(Player* p, int cmd, int arg) {
  for (int i = 0; i < 200 && p->cmd != kCmdNone; i++) sceKernelDelayThread(10 * 1000);
  p->cmd_arg = arg;
  __sync_synchronize();
  p->cmd = cmd;
  for (int i = 0; i < 200 && p->cmd != kCmdNone; i++) sceKernelDelayThread(10 * 1000);
}

// ---- the channel ----------------------------------------------------------------------

// `url` as Dart sends it: a device path (`ux0:...`), or one behind `file://`.
static void url_to_path(const char* url, char* out, size_t cap) {
  if (strncmp(url, "file://", 7) == 0) url += 7;
  if (url[0] == '/' && strstr(url, ":") != NULL && url[1] != '/') url++;
  if (strncmp(url, "./", 2) == 0) url += 2;
  snprintf(out, cap, "%s", url);
}

static int set_source(Player* p, const char* path, int total, int head, char* out, size_t cap) {
  command(p, kCmdRelease, 0);
  snprintf(p->path, sizeof p->path, "%s", path);
  p->streaming = total > 0;
  p->total = total > 0 ? (int64_t)(unsigned)total : 0;
  p->want = p->rd = 0;
  p->stalled = p->closing = 0;
  p->err = 0;
  p->err_what[0] = 0;
  ranges_clear(p);
  if (p->streaming) ranges_add(p, 0, (int64_t)(unsigned)head);
  p->fd = sceIoOpen(path, SCE_O_RDONLY, 0);
  if (p->fd < 0) return fvita_reply_err(out, cap, "source", path, p->fd);
  p->reader.ctx = p;
  p->reader.read_at = file_read;
  if (p->streaming) {
    p->reader.size = (uint64_t)p->total;
  } else {
    const SceOff end = sceIoLseek(p->fd, 0, SCE_SEEK_END);
    p->reader.size = end < 0 ? 0 : (uint64_t)end;
  }
  int err = 0;
  p->soft = soft_open(&p->reader, &err);
  if (!p->soft) {
    sceIoClose(p->fd);
    p->fd = -1;
    const char* why = err == SOFT_UNSUPPORTED ? "not an MP3 or AAC file this player can decode"
                      : err == SOFT_IO       ? "cannot read the start of the file"
                                             : "cannot open";
    fvita_log("just_audio_vita", "%s: %s (%d) %s", p->id, why, err, path);
    return fvita_reply_err(out, cap, "source", why, err);
  }
  p->dur = soft_duration(p->soft);
  reset_decode(p, 0);
  p->state = kPrepared;
  p->ev_prepared++;
  p->gain_dirty = 1;
  fvita_log("just_audio_vita", "%s: opened %s%s, %.1f s", p->id, p->streaming ? "streaming " : "", path, p->dur);
  return fvita_reply_ok(out, cap, "{\"kind\":\"soft\",\"duration_ms\":%llu}", (unsigned long long)(p->dur * 1000.0));
}

static int poll_reply(Player* p, char* out, size_t cap) {
  char durs[24];
  if (p->soft == NULL || p->dur <= 0) snprintf(durs, sizeof durs, "null");
  else snprintf(durs, sizeof durs, "%llu", (unsigned long long)(p->dur * 1000.0));
  return fvita_reply_ok(out, cap,
                        "{\"state\":%d,\"pos\":%llu,\"dur\":%s,\"prepared\":%u,\"complete\":%u,\"seek\":%u,"
                        "\"err\":%d,\"err_what\":\"%s\",\"stall\":%d,\"want\":%lld,\"rd\":%lld}",
                        p->state, (unsigned long long)(p->pos_s * 1000.0), durs, p->ev_prepared, p->ev_complete,
                        p->ev_seek, p->err, p->err_what, (int)p->stalled, (long long)p->want, (long long)p->rd);
}

static int handle(const char* method, const char* body, size_t len, char* out, size_t cap) {
  char id[40];
  if (fvita_json_str(body, len, "id", id, sizeof id) <= 0) return fvita_reply_err(out, cap, "args", "no id", 0);
  // Dart feeds bytes while another call may be waiting on the player thread,
  // so this one does not take the global lock.
  if (strcmp(method, "ranges") == 0) {
    Player* q = find(id);
    if (q == NULL) return fvita_reply_err(out, cap, "args", "no such player", 0);
    ranges_add(q, (int64_t)(unsigned)fvita_json_int(body, len, "s", 0), (int64_t)(unsigned)fvita_json_int(body, len, "e", 0));
    return fvita_reply_ok(out, cap, "null");
  }
  // Progress is read-only and Dart asks for it while a setSource that is itself
  // waiting for bytes holds the lock, so it does not take the lock either.
  if (strcmp(method, "poll") == 0) {
    Player* q = find(id);
    if (q == NULL) return fvita_reply_err(out, cap, "state", "no such player; create first", 0);
    return poll_reply(q, out, cap);
  }
  lock();
  int n;
  Player* p = find(id);
  if (strcmp(method, "create") == 0) {
    if (p == NULL) {
      for (int i = 0; i < kPlayers && p == NULL; i++) {
        if (g_players[i].id[0] == 0) p = &g_players[i];
      }
      if (p == NULL) {
        n = fvita_reply_err(out, cap, "failed", "players already in use", 0);
        unlock();
        return n;
      }
      memset(p, 0, sizeof *p);
      snprintf(p->id, sizeof p->id, "%s", id);
      p->port = -1;
      p->fd = -1;
      p->volume = 1;
      p->speed = 1;
      p->son_speed = 1;
      p->alive = 1;
      // A little above the UI threads (default 0xA0; lower runs first), and a
      // stack big enough for the AAC decoder.
      p->thread = sceKernelCreateThread("fvita-just-audio", player_thread, 0x60, 0x40000, 0, 0, NULL);
      if (p->thread < 0) {
        n = fvita_reply_err(out, cap, "failed", "sceKernelCreateThread", p->thread);
        p->id[0] = 0;
        unlock();
        return n;
      }
      sceKernelStartThread(p->thread, sizeof p, &p);
    }
    n = fvita_reply_ok(out, cap, "null");
  } else if (p == NULL) {
    n = strcmp(method, "dispose") == 0 ? fvita_reply_ok(out, cap, "null")
                                       : fvita_reply_err(out, cap, "state", "no such player; create first", 0);
  } else if (strcmp(method, "dispose") == 0) {
    command(p, kCmdQuit, 0);
    SceUInt timeout = 2000 * 1000;
    sceKernelWaitThreadEnd(p->thread, NULL, &timeout);
    fvita_thread_delete(p->thread);
    p->id[0] = 0;
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "setSource") == 0) {
    char url[256] = "";
    if (fvita_json_str(body, len, "url", url, sizeof url) <= 0) {
      n = fvita_reply_err(out, cap, "args", "no url", 0);
    } else {
      char path[256];
      url_to_path(url, path, sizeof path);
      // `total`: the full size of a file Dart is still filling; `head`: the
      // bytes already in it from the start.
      n = set_source(p, path, fvita_json_int(body, len, "total", 0), fvita_json_int(body, len, "head", 0), out, cap);
    }
  } else if (strcmp(method, "resume") == 0) {
    p->err = 0;
    command(p, kCmdPlay, 0);
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "pause") == 0) {
    command(p, kCmdPause, 0);
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "stop") == 0) {
    command(p, kCmdPause, 0);
    command(p, kCmdSeek, 0);
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "release") == 0) {
    command(p, kCmdRelease, 0);
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "seek") == 0) {
    command(p, kCmdSeek, fvita_json_int(body, len, "ms", 0));
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "setVolume") == 0) {
    char v[24] = "1";
    fvita_json_str(body, len, "volume", v, sizeof v);
    p->volume = (float)atof(v);
    p->gain_dirty = 1;
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "setSpeed") == 0) {
    // Whole thousandths, so a JSON number needs no float parser here.
    const int milli = fvita_json_int(body, len, "milli", 1000);
    p->speed = milli < 500 ? 0.5f : milli > 3000 ? 3.0f : (float)milli / 1000.0f;
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "setReleaseMode") == 0 || strcmp(method, "setBalance") == 0) {
    n = fvita_reply_ok(out, cap, "null");
  } else {
    n = fvita_reply_err(out, cap, "unknown", method, 0);
  }
  unlock();
  return n;
}

__attribute__((constructor)) static void reg(void) {
  g_lock = sceKernelCreateMutex("fvita-just-audio", 0, 0, NULL);
  g_rlock = sceKernelCreateMutex("fvita-just-audio-r", 0, 0, NULL);
  fvita_channel_register("vita/just_audio", handle);
}
