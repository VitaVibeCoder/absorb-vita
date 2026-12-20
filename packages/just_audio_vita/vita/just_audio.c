// just_audio on the Vita: the C half.
//
// A player is a thread. It decodes in software (MP3 with minimp3, AAC in
// MP4/M4A/M4B with Helix AAC), changes speed with Sonic, and writes
// 1024-frame grains to a BGM sceAudioOut port opened at the track's own
// sample rate and channel count, the way ABSvita does. Nothing here uses the
// console's sceAvPlayer or sceAudiodec.
//
// A source is a file on the card or an http(s) URL. A URL is streamed the way
// ABSvita does it: a fetch thread keeps a 4 MB ring buffer filled with one
// ranged GET (HTTPS through mbedTLS), and an MP4's index is read through a
// small block cache on a second connection, so a long book starts at once and
// a seek only refetches what it needs.
#include <fvita_plugin.h>

#include <psp2/audioout.h>
#include <psp2/io/fcntl.h>
#include <psp2/kernel/processmgr.h>
#include <psp2/kernel/threadmgr.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "net/blockcache.h"
#include "net/trace.h"
#include "net/http.h"
#include "net/httpsrc.h"
#include "soft.h"
#include "sonic/sonic.h"

enum { kPlayers = 6, kOutFrames = 1024 };
enum { kIdle, kPrepared, kPlaying, kPaused, kCompleted };
enum { kCmdNone, kCmdPlay, kCmdPause, kCmdSeek, kCmdRelease, kCmdQuit, kCmdOpen };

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

  // A URL source (see the top of the file), and what the open command needs.
  SceUID netlock;
  HttpSrc* hs;
  BlockCache* bc;
  char open_path[512];
  char open_hdrs[1024];
  volatile int opening;
  volatile int open_gen;   // bumped by each setSource; an older open must not clear `opening`
  volatile int interrupt;  // a command is waiting: blocked reads give up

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

static void lock(void) {
  if (g_lock >= 0) sceKernelLockMutex(g_lock, 1, NULL);
}
static void unlock(void) {
  if (g_lock >= 0) sceKernelUnlockMutex(g_lock, 1);
}

static Player* find(const char* id) {
  for (int i = 0; i < kPlayers; i++) {
    if (g_players[i].id[0] && strcmp(g_players[i].id, id) == 0) return &g_players[i];
  }
  return NULL;
}

// The Reader for a file on the card.
static int file_read(void* ctx, uint64_t off, void* buf, uint32_t n) {
  Player* p = ctx;
  if (p->fd < 0) return -1;
  const int got = sceIoPread(p->fd, buf, (SceSize)n, (SceOff)off);
  return got < 0 ? -1 : got;
}

// Lets a blocked network read give up, or go on.
static void interrupt_io(Player* p, int on) {
  p->interrupt = on;
  if (p->netlock < 0) return;
  sceKernelLockMutex(p->netlock, 1, NULL);
  if (p->hs) httpsrc_interrupt(p->hs, on);
  if (p->bc) bc_interrupt(p->bc, on);
  sceKernelUnlockMutex(p->netlock, 1);
}

static int p_abort(void* ud) {
  Player* p = ud;
  return p->interrupt || !p->alive;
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
      if (p->hs && httpsrc_state(p->hs) == HSRC_FAILED) return -1;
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
  // A pause closes the port; resume reopens it at the same format.
  if (p->port < 0 && p->port_rate && p->port_ch && open_port(p, p->port_rate, p->port_ch) != 0) {
    p->state = kPaused;
    return;
  }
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
  jav_trace(1, "%s release begin", p->id);
  close_port(p);
  if (p->son) {
    sonicDestroyStream(p->son);
    p->son = NULL;
  }
  soft_close(p->soft);
  p->soft = NULL;
  if (p->netlock >= 0) sceKernelLockMutex(p->netlock, 1, NULL);
  HttpSrc* hs = p->hs;
  BlockCache* bc = p->bc;
  p->hs = NULL;
  p->bc = NULL;
  if (p->netlock >= 0) sceKernelUnlockMutex(p->netlock, 1);
  if (hs) httpsrc_close(hs);
  if (bc) bc_close(bc);
  if (p->fd >= 0) sceIoClose(p->fd);
  p->fd = -1;
  p->dur = 0;
  p->pos_s = 0;
  p->dec_frames = p->dec_pos = 0;
  p->state = kIdle;
  jav_trace(1, "%s release end", p->id);
}

static void do_open(Player* p);

static void do_cmd(Player* p) {
  const int cmd = p->cmd;
  const int arg = p->cmd_arg;
  p->cmd = kCmdNone;  // taken: the caller may go on while this runs
  if (cmd != kCmdOpen) interrupt_io(p, 0);
  switch (cmd) {
    case kCmdOpen:
      interrupt_io(p, 0);
      do_open(p);
      break;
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
  interrupt_io(p, 1);  // a read blocked on the network gives up, then the command runs
  for (int i = 0; i < 300 && p->cmd != kCmdNone; i++) sceKernelDelayThread(10 * 1000);
  p->cmd_arg = arg;
  __sync_synchronize();
  p->cmd = cmd;
  for (int i = 0; i < 300 && p->cmd != kCmdNone; i++) sceKernelDelayThread(10 * 1000);
}

// ---- the channel ----------------------------------------------------------------------

// `url` as Dart sends it: a device path (`ux0:...`), or one behind `file://`.
static int is_url(const char* s);
static void url_to_path(const char* url, char* out, size_t cap) {
  if (strncmp(url, "file://", 7) == 0) url += 7;
  if (url[0] == '/' && strstr(url, ":") != NULL && url[1] != '/') url++;
  if (strncmp(url, "./", 2) == 0) url += 2;
  snprintf(out, cap, "%s", url);
}

static int is_url(const char* s) { return strncmp(s, "http://", 7) == 0 || strncmp(s, "https://", 8) == 0; }

static void open_failed(Player* p, int code, const char* why) {
  p->err = code ? code : -1;
  snprintf(p->err_what, sizeof p->err_what, "%s", why);
  fvita_log("just_audio_vita", "%s: open failed: %s (%d)", p->id, why, code);
}

// Runs on the player thread (kCmdOpen): opens p->open_path, a file on the card
// or a URL, and leaves the player prepared. p->opening is 1 until it is done.
static void do_open(Player* p) {
  const int gen = p->open_gen;
  jav_trace(1, "%s open begin gen=%d %.60s", p->id, gen, p->open_path);
  release_source(p);
  p->err = 0;
  p->err_what[0] = 0;
  Reader media, tables;
  memset(&media, 0, sizeof media);
  int ok = 0;
  if (is_url(p->open_path)) {
    char hbuf[1024];
    const char* hv[10];
    snprintf(hbuf, sizeof hbuf, "%s", p->open_hdrs);
    http_headers_split(hbuf, hv, 10);
    // How big is it, and does the server do ranges? One tiny request says.
    HttpConn* c = http_conn_new();
    HttpRangeResult res;
    const int rc = c ? http_get_range(c, p->open_path, hv, 0, 1, NULL, p_abort, p, &res) : -1;
    http_conn_free(c);
    if (p->interrupt) {
      if (gen == p->open_gen) p->opening = 0;
      return;
    }
    if (rc != 0 || res.status != 206 || res.total == 0) {
      char why[128];
      if (rc != 0) snprintf(why, sizeof why, "cannot reach the server: %s", res.err);
      else if (res.status == 200) snprintf(why, sizeof why, "the server does not support ranges");
      else snprintf(why, sizeof why, "HTTP %d", res.status);
      open_failed(p, res.status ? res.status : -1, why);
      if (gen == p->open_gen) p->opening = 0;
      return;
    }
    const uint64_t total = res.total;
    BlockCache* bc = bc_open(p->open_path, total, p->open_hdrs, 16);
    HttpSrc* hs = httpsrc_open(p->open_path, total, p->open_hdrs);
    sceKernelLockMutex(p->netlock, 1, NULL);
    p->bc = bc;
    p->hs = hs;
    sceKernelUnlockMutex(p->netlock, 1);
    if (!bc || !hs) {
      open_failed(p, -1, !bc ? "out of memory (index cache)" : "out of memory (stream buffer or thread)");
      release_source(p);
      if (gen == p->open_gen) p->opening = 0;
      return;
    }
    media = httpsrc_reader(hs);
    tables = bc_reader(bc);
  } else {
    p->fd = sceIoOpen(p->open_path, SCE_O_RDONLY, 0);
    if (p->fd < 0) {
      open_failed(p, p->fd, "cannot open the file");
      if (gen == p->open_gen) p->opening = 0;
      return;
    }
    const SceOff end = sceIoLseek(p->fd, 0, SCE_SEEK_END);
    media.ctx = p;
    media.read_at = file_read;
    media.size = end < 0 ? 0 : (uint64_t)end;
    tables = media;
  }
  int err = 0;
  p->soft = soft_open(&media, &tables, &err);
  if (!p->soft) {
    if (p->interrupt) {
      release_source(p);
      if (gen == p->open_gen) p->opening = 0;
      return;
    }
    open_failed(p, err,
                err == SOFT_UNSUPPORTED ? "not an MP3 or AAC file this player can decode"
                : err == SOFT_IO        ? "cannot read the start of the file"
                                        : "cannot open");
    release_source(p);
    if (gen == p->open_gen) p->opening = 0;
    return;
  }
  p->dur = soft_duration(p->soft);
  reset_decode(p, 0);
  p->state = kPrepared;
  p->gain_dirty = 1;
  ok = 1;
  fvita_log("just_audio_vita", "%s: opened %s%s, %.1f s", p->id, p->hs ? "stream " : "", p->open_path, p->dur);
  jav_trace(1, "%s open done %.1f s", p->id, p->dur);
  if (ok) p->ev_prepared++;
  if (gen == p->open_gen) p->opening = 0;
}

static int set_source(Player* p, const char* path, const char* hdrs, char* out, size_t cap) {
  // Memory is tight (the Dart runtime aborts when it cannot allocate), so a
  // new stream may not start while an old player still holds one: the old
  // player gives its source up. A later open on it starts from scratch anyway.
  if (is_url(path)) {
    for (int i = 0; i < kPlayers; i++) {
      Player* q = &g_players[i];
      if (q != p && q->id[0] && (q->hs || q->bc)) command(q, kCmdRelease, 0);
    }
  }
  p->open_gen++;
  p->opening = 1;
  snprintf(p->open_path, sizeof p->open_path, "%s", path);
  snprintf(p->open_hdrs, sizeof p->open_hdrs, "%s", hdrs);
  command(p, kCmdOpen, 0);
  // The open runs on the player thread and may take a while (a server to
  // reach, an index to read); Dart waits on `poll` (opening, prepared, err).
  return fvita_reply_ok(out, cap, "{\"pending\":1}");
}

static int poll_reply(Player* p, char* out, size_t cap) {
  static uint64_t last_beat;
  const uint64_t now = sceKernelGetProcessTimeWide() / 1000ULL;
  if (p->soft && now - last_beat > 5000) {
    last_beat = now;
    jav_trace(0, "%s beat state=%d pos=%.0f net=%d", p->id, p->state, p->pos_s, p->hs ? httpsrc_state(p->hs) : -1);
  }
  char durs[24];
  if (p->soft == NULL || p->dur <= 0) snprintf(durs, sizeof durs, "null");
  else snprintf(durs, sizeof durs, "%llu", (unsigned long long)(p->dur * 1000.0));
  const int hs = p->hs ? httpsrc_state(p->hs) : HSRC_OK;
  return fvita_reply_ok(out, cap,
                        "{\"state\":%d,\"pos\":%llu,\"dur\":%s,\"prepared\":%u,\"complete\":%u,\"seek\":%u,"
                        "\"err\":%d,\"err_what\":\"%s\",\"opening\":%d,\"stall\":%d,\"net\":%d}",
                        p->state, (unsigned long long)(p->pos_s * 1000.0), durs, p->ev_prepared, p->ev_complete,
                        p->ev_seek, p->err, p->err_what, (int)p->opening, hs == HSRC_OK ? 0 : 1, hs);
}

static int handle(const char* method, const char* body, size_t len, char* out, size_t cap) {
  char id[40];
  if (fvita_json_str(body, len, "id", id, sizeof id) <= 0) return fvita_reply_err(out, cap, "args", "no id", 0);
  // Dart feeds bytes while another call may be waiting on the player thread,
  // so this one does not take the global lock.
  if (strcmp(method, "ranges") == 0) {
    Player* q = find(id);
    if (q == NULL) return fvita_reply_err(out, cap, "args", "no such player", 0);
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
      p->netlock = sceKernelCreateMutex("fvita-just-audio-n", 0, 0, NULL);
      p->volume = 1;
      p->speed = 1;
      p->son_speed = 1;
      p->alive = 1;
      // A little above the UI threads (default 0xA0; lower runs first), and a
      // stack big enough for the AAC and MP3 decoders.
      p->thread = sceKernelCreateThread("fvita-just-audio", player_thread, 0x60, 0x20000, 0, 0, NULL);
      if (p->thread < 0) {
        n = fvita_reply_err(out, cap, "failed", "sceKernelCreateThread", p->thread);
        p->id[0] = 0;
        unlock();
        return n;
      }
      sceKernelStartThread(p->thread, sizeof p, &p);
      jav_trace(1, "%s created", p->id);
    }
    n = fvita_reply_ok(out, cap, "null");
  } else if (p == NULL) {
    n = strcmp(method, "dispose") == 0 ? fvita_reply_ok(out, cap, "null")
                                       : fvita_reply_err(out, cap, "state", "no such player; create first", 0);
  } else if (strcmp(method, "dispose") == 0) {
    jav_trace(1, "%s dispose begin", p->id);
    command(p, kCmdQuit, 0);
    SceUInt timeout = 2000 * 1000;
    sceKernelWaitThreadEnd(p->thread, NULL, &timeout);
    fvita_thread_delete(p->thread);
    if (p->netlock >= 0) sceKernelDeleteMutex(p->netlock);
    p->netlock = -1;
    jav_trace(1, "%s dispose end", p->id);
    p->id[0] = 0;
    n = fvita_reply_ok(out, cap, "null");
  } else if (strcmp(method, "setSource") == 0) {
    char url[512] = "";
    if (fvita_json_str(body, len, "url", url, sizeof url) <= 0) {
      n = fvita_reply_err(out, cap, "args", "no url", 0);
    } else {
      char hdrs[1024] = "";
      fvita_json_str(body, len, "headers", hdrs, sizeof hdrs);
      char path[512];
      if (is_url(url)) snprintf(path, sizeof path, "%s", url);
      else url_to_path(url, path, sizeof path);
      n = set_source(p, path, hdrs, out, cap);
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
  fvita_channel_register("vita/just_audio", handle);
}
