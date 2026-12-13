# just_audio_vita

PS Vita backend for `just_audio`. The Dart half (`lib/`) is the playlist and
the download cache; the C half (`vita/just_audio.c`, a fork of
audioplayers_vita's player) decodes MP3 with sceAudiodec and AAC/M4A/M4B with
sceAvPlayer.

v0.2: the C player is this package's own (channel `vita/just_audio`), with
higher thread priorities and a port layout chosen from the real frame size,
and it logs the first audio frame's details as `just_audio_vita: ... first frame`.

Limits: network sources download to the card before playing (next track
prefetched); speed, pitch, skip-silence and shuffle are accepted but ignored.
