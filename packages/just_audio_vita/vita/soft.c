#include "soft.h"

#include <stdlib.h>
#include <string.h>

#define MINIMP3_IMPLEMENTATION
#include "minimp3.h"

#include "abs/aacstream.h"
#include "abs/mp3.h"
#include "abs/mp4.h"

enum { K_MP3, K_AAC };
enum { kInCap = 16 * 1024, kInStep = 4096, kInLow = 2560 };

struct Soft {
  int kind;
  Reader media, tables;
  // AAC
  AacStream aac;
  int aac_open;
  int16_t pcm[AACS_MAX_PCM];
  int pcm_frames, pcm_pos, pcm_ch, pcm_rate;
  // MP3
  Mp3Info mi;
  mp3dec_t dec;
  uint64_t pos;  // file offset of the next byte to read into `in`
  uint8_t in[kInCap];
  int in_len, in_at, eof;
  int16_t mp3pcm[MINIMP3_MAX_SAMPLES_PER_FRAME];
};

Soft* soft_open(const Reader* r, const Reader* tables, int* err) {
  *err = 0;
  uint8_t head[16];
  memset(head, 0, sizeof head);
  const uint32_t want = r->size < sizeof head ? (uint32_t)r->size : (uint32_t)sizeof head;
  if (want < 8 || reader_read_full(r, 0, head, want) != 0) {
    *err = SOFT_IO;
    return NULL;
  }
  Soft* s = calloc(1, sizeof *s);
  if (!s) {
    *err = SOFT_ERR;
    return NULL;
  }
  s->media = *r;
  s->tables = tables ? *tables : *r;
  const int mp4 = memcmp(head + 4, "ftyp", 4) == 0;
  const int mp3 = memcmp(head, "ID3", 3) == 0 || (head[0] == 0xFF && (head[1] & 0xE0) == 0xE0);
  if (mp4) {
    uint64_t off = 0, size = 0;
    if (mp4_find_moov(&s->tables, &off, &size) != 0) {
      *err = SOFT_UNSUPPORTED;
      goto fail;
    }
    if (aacs_open_at(&s->aac, &s->media, &s->tables, off, size) != 0) {
      *err = SOFT_UNSUPPORTED;  // not AAC (or not decodable)
      goto fail;
    }
    s->aac_open = 1;
    s->kind = K_AAC;
    return s;
  }
  if (mp3) {
    if (mp3_probe(&s->media, &s->mi) != 0) {
      *err = SOFT_UNSUPPORTED;
      goto fail;
    }
    s->kind = K_MP3;
    s->pos = s->mi.audio_start;
    mp3dec_init(&s->dec);
    return s;
  }
  *err = SOFT_UNSUPPORTED;
fail:
  soft_close(s);
  return NULL;
}

int soft_seek(Soft* s, double t, double* actual) {
  s->pcm_frames = s->pcm_pos = 0;
  if (s->kind == K_AAC) return aacs_seek(&s->aac, t, actual) == 0 ? 0 : SOFT_ERR;
  s->pos = t <= 0 ? s->mi.audio_start : mp3_offset_for_time(&s->mi, t);
  s->in_len = s->in_at = s->eof = 0;
  mp3dec_init(&s->dec);  // resyncs on the next frame
  if (actual) *actual = t < 0 ? 0 : t;
  return 0;
}

static int read_mp3(Soft* s, int16_t* out, int max_frames, int* channels, int* rate) {
  (void)max_frames;  // a frame is at most 1152 per channel; callers give more
  for (;;) {
    int avail = s->in_len - s->in_at;
    if (avail < kInLow && !s->eof) {
      // Slide the rest down and top the window up. If the read fails, nothing
      // has been consumed and the caller can try again.
      memmove(s->in, s->in + s->in_at, (size_t)avail);
      s->in_len = avail;
      s->in_at = 0;
      const int k = s->media.read_at(s->media.ctx, s->pos, s->in + s->in_len, kInStep);
      if (k == -3) return SOFT_INTERRUPTED;
      if (k < 0) return SOFT_IO;
      if (k == 0) {
        s->eof = 1;
      } else {
        s->in_len += k;
        s->pos += (uint64_t)k;
      }
      avail = s->in_len - s->in_at;
    }
    if (avail <= 0) return SOFT_EOF;
    mp3dec_frame_info_t fi;
    const int n = mp3dec_decode_frame(&s->dec, s->in + s->in_at, avail, s->mp3pcm, &fi);
    s->in_at += fi.frame_bytes;
    if (n > 0 && fi.frame_bytes > 0) {
      memcpy(out, s->mp3pcm, (size_t)n * (size_t)fi.channels * sizeof(int16_t));
      *channels = fi.channels;
      *rate = fi.hz;
      return n;
    }
    if (fi.frame_bytes == 0) {
      // No frame in what is there: more data, or garbage to step over.
      if (s->eof) return SOFT_EOF;
      if (avail >= kInLow) s->in_at += 1;
      else if (s->in_len - s->in_at == avail && s->in_len == kInCap) s->in_at += 1;
    }
  }
}

int soft_read(Soft* s, int16_t* out, int max_frames, int* channels, int* rate) {
  if (s->kind == K_MP3) return read_mp3(s, out, max_frames, channels, rate);
  if (s->pcm_pos >= s->pcm_frames) {
    int frames = 0, ch = 0, rt = 0;
    const int rc = aacs_decode(&s->aac, s->pcm, &frames, &ch, &rt);
    if (rc == 1) return SOFT_EOF;
    if (rc == -3) return SOFT_INTERRUPTED;
    if (rc == -2) return SOFT_IO;
    if (rc < 0) return SOFT_ERR;
    s->pcm_frames = frames;
    s->pcm_pos = 0;
    s->pcm_ch = ch;
    s->pcm_rate = rt;
  }
  int n = s->pcm_frames - s->pcm_pos;
  if (n > max_frames) n = max_frames;
  memcpy(out, s->pcm + s->pcm_pos * s->pcm_ch, (size_t)n * (size_t)s->pcm_ch * sizeof(int16_t));
  s->pcm_pos += n;
  *channels = s->pcm_ch;
  *rate = s->pcm_rate;
  return n;
}

double soft_duration(const Soft* s) {
  if (s->kind == K_AAC) return mp4_duration(&s->aac.mp4);
  return s->mi.duration;
}

void soft_close(Soft* s) {
  if (!s) return;
  if (s->aac_open) aacs_close(&s->aac);
  free(s);
}
