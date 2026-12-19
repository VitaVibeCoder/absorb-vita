# just_audio_vita

PS Vita backend for `just_audio`.

- `lib/`: the playlist (concatenated and clipped sources) and the polling that
  turns the C player's state into just_audio events.
- `vita/`: the C player. Software decoding as ABSvita does it (minimp3, Helix
  AAC, ABSvita's MP4 demuxer, Sonic for speed), a 1024-frame BGM sceAudioOut
  port at the track's own rate and channels, and for URLs its own HTTPS client
  (`vita/net/`, mbedTLS) with a 4 MB ring buffer and an MP4 index block cache,
  ported from ABSvita. Certificates are not verified, as in ABSvita.

mbedTLS is not in this repository. The build workflow clones it to
`vita/mbedtls` (v2.28.8) before `flutter-vita build`; `vita/plugin.cmake` stops
with the exact command if it is missing.

Third-party code: ABSvita's core (MIT, `vita/abs/`, `vita/net/`), Helix AAC
(RealNetworks; `vita/helix-aac/readme.txt`), Sonic (Apache 2.0), minimp3 (CC0),
mbedTLS (Apache 2.0).

Limits: pitch and skip-silence are accepted but ignored; shuffle is ignored.
