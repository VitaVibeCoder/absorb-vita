# just_audio_vita

PS Vita backend for `just_audio`, layered on `audioplayers_vita`'s C player
(MP3 via sceAudiodec, AAC/M4A/M4B via sceAvPlayer).

v0.1 limits: network sources download to the card before playing (next track
prefetched); speed, pitch, skip-silence and shuffle are accepted but ignored.
