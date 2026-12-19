// Software decoding of one track: MP3 (minimp3) or AAC in an MP4/M4A/M4B
// (Helix AAC, through ABSvita's MP4 demuxer), read through a Reader.
#ifndef JAV_SOFT_H
#define JAV_SOFT_H
#include <stdint.h>

#include "abs/reader.h"

enum { SOFT_EOF = 0, SOFT_ERR = -1, SOFT_IO = -2, SOFT_INTERRUPTED = -3, SOFT_UNSUPPORTED = -4 };
#define SOFT_MAX_FRAMES 4096

typedef struct Soft Soft;

// Sniffs the first bytes: ID3 or an MPEG sync is MP3, `ftyp` is MP4. `tables` is
// where an MP4's index is read from (random access); pass the same reader as
// `media` when there is only one.
Soft* soft_open(const Reader* media, const Reader* tables, int* err);
// Seek to t seconds; *actual is where it landed. 0 ok.
int soft_seek(Soft* s, double t, double* actual);
// Interleaved s16. Frames (>0), SOFT_EOF, or a negative code; SOFT_IO and
// SOFT_INTERRUPTED are retryable (nothing was consumed).
int soft_read(Soft* s, int16_t* out, int max_frames, int* channels, int* rate);
double soft_duration(const Soft* s);  // seconds, 0 if unknown
void soft_close(Soft* s);

#endif
