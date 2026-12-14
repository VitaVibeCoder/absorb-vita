# just_audio_vita

PS Vita backend for `just_audio`.

- `lib/`: the playlist (concatenated and clipped sources) and the streaming
  downloader (ranged GETs into a file on the card).
- `vita/`: the C player. Software decoding, as ABSvita does it: minimp3 for
  MP3, Helix AAC and ABSvita's MP4 demuxer for M4A/M4B, Sonic for speed, and a
  1024-frame BGM sceAudioOut port opened at the track's own rate and channels.
  It reads only byte ranges Dart has said are in the file and waits for the
  rest.

Third-party code in `vita/`: ABSvita's core (MIT, `abs/`), Helix AAC
(RealNetworks; `helix-aac/readme.txt`), Sonic (Apache 2.0), minimp3 (CC0).

Limits: pitch and skip-silence are accepted but ignored; shuffle is ignored.
