// just_audio on the PS Vita.
//
// The console half is vita/just_audio.c: software decoding (minimp3, Helix
// AAC through ABSvita's MP4 demuxer), Sonic for speed, and a 1024-frame
// sceAudioOut port at the track's own rate and channel count, driven over the
// `vita/just_audio` channel. This file is the rest: a playlist (just_audio's concatenated and
// clipped sources), and a download-then-play cache for network sources.
//
// Network sources stream: the first request is a ranged GET that fills a
// file on the card from the front; the C player reads only ranges it has been
// told are there and waits for the rest, and Dart (re)starts ranged requests
// where it is waiting. When a server cannot range, or an MP4 keeps its index
// after its audio, the track is downloaded whole first instead.
//
// Limits of this version (pitch and skip-silence are accepted and ignored):
//   * playback speed, pitch and skip-silence are accepted and ignored;
//   * shuffle is ignored; loop one and loop all work.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

class JustAudioVita extends JustAudioPlatform {
  static void registerWith() {
    JustAudioPlatform.instance = JustAudioVita();
  }

  final _players = <String, _VitaPlayer>{};
  static int _serial = 0;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    if (_players.containsKey(request.id)) {
      throw PlatformException(
        code: 'error',
        message: 'Platform player ${request.id} already exists',
      );
    }
    final player = _VitaPlayer(request.id, 'ja${_serial++}');
    await player.create();
    _players[request.id] = player;
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    await _players.remove(request.id)?.shutdown();
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    final all = _players.values.toList();
    _players.clear();
    for (final p in all) {
      await p.shutdown();
    }
    return DisposeAllPlayersResponse();
  }
}

const _channel = MethodChannel('vita/just_audio', JSONMethodCodec());

// The C player's state numbers (just_audio.c).
const _cCompleted = 4;

class _Track {
  _Track(this.uri, this.headers, this.clipStart, this.clipEnd);
  final String uri;
  final Map<String, String>? headers;
  final Duration? clipStart;
  final Duration? clipEnd;
}

class _VitaPlayer extends AudioPlayerPlatform {
  _VitaPlayer(String id, this._cid) : super(id);

  final String _cid;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  List<_Track> _tracks = [];
  String _rootId = '';
  int _index = 0;
  bool _playing = false;
  ProcessingStateMessage _state = ProcessingStateMessage.idle;
  LoopModeMessage _loop = LoopModeMessage.off;
  double _volume = 1.0;

  int _posMs = 0; // within the current item (clip-relative)
  int? _durMs; // of the current item (clip-relative)
  int? _bufferedMs;
  int _cComplete = 0;
  int _cErr = 0;
  int _cState = 0;
  int _gen = 0; // bumps on every load or track switch, to drop stale work
  Timer? _timer;
  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0);
  Completer<void>? _play;
  _Streamer? _stream;
  bool _stalled = false;
  bool _polling = false;
  bool _handlingEnd = false;

  Future<Map<Object?, Object?>?> _c(String method,
      [Map<String, Object?>? args]) {
    return _channel.invokeMethod<Map<Object?, Object?>>(
        method, {'id': _cid, ...?args});
  }

  Future<void> create() async {
    await _c('create');
    await _c('setReleaseMode', {'mode': 2}); // stop: keep the source after it ends
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  Future<void> shutdown() async {
    _timer?.cancel();
    _timer = null;
    _finishPlay();
    try {
      await _c('dispose');
    } catch (_) {}
    await _stream?.close();
    _stream = null;
    await _events.close();
  }

  // ---- events -------------------------------------------------------------

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit() {
    if (_events.isClosed) return;
    _lastEmit = DateTime.now();
    final dur = _durMs;
    final st = _stream;
    if (st != null && dur != null && st.total > 0) {
      final end = st.endFrom(st.lastRd);
      var b = (dur * end / st.total).round();
      if (b > dur) b = dur;
      if (b < _posMs) b = _posMs;
      _bufferedMs = b;
    }
    _events.add(PlaybackEventMessage(
      processingState: _state,
      updateTime: _lastEmit,
      updatePosition: Duration(milliseconds: _posMs),
      bufferedPosition: Duration(
          milliseconds: _bufferedMs ?? dur ?? _posMs),
      duration: dur == null ? null : Duration(milliseconds: dur),
      icyMetadata: null,
      currentIndex: _tracks.isEmpty ? null : _index,
      androidAudioSessionId: null,
    ));
  }

  void _emitError(String code, String message) {
    if (!_events.isClosed) {
      _events.addError(PlatformException(code: code, message: message));
    }
  }

  void _finishPlay() {
    final c = _play;
    _play = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  // ---- sources ------------------------------------------------------------

  static void _flatten(AudioSourceMessage m, List<_Track> out) {
    if (m is ConcatenatingAudioSourceMessage) {
      for (final c in m.children) {
        _flatten(c, out);
      }
    } else if (m is LoopingAudioSourceMessage) {
      for (var i = 0; i < m.count; i++) {
        _flatten(m.child, out);
      }
    } else if (m is ClippingAudioSourceMessage) {
      out.add(_Track(m.child.uri, m.child.headers, m.start, m.end));
    } else if (m is UriAudioSourceMessage) {
      out.add(_Track(m.uri, m.headers, null, null));
    } else {
      throw PlatformException(
          code: 'unsupported', message: 'Audio source ${m.runtimeType}');
    }
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final gen = ++_gen;
    final tracks = <_Track>[];
    _flatten(request.audioSourceMessage, tracks);
    if (tracks.isEmpty) {
      throw PlatformException(code: 'abort', message: 'Nothing to play');
    }
    _rootId = request.audioSourceMessage.id;
    _tracks = tracks;
    _index = (request.initialIndex ?? 0).clamp(0, tracks.length - 1);
    await _openTrack(_index, request.initialPosition ?? Duration.zero, gen,
        loading: true);
    return LoadResponse(
        duration: _durMs == null ? null : Duration(milliseconds: _durMs!));
  }

  // Opens track [i], leaves the C player prepared at [start] within it.
  Future<void> _openTrack(int i, Duration start, int gen,
      {bool loading = false}) async {
    _index = i;
    _posMs = 0;
    _durMs = null;
    _bufferedMs = 0;
    _stalled = false;
    _state = loading
        ? ProcessingStateMessage.loading
        : ProcessingStateMessage.buffering;
    _emit();
    final old = _stream;
    _stream = null;
    final t = _tracks[i];
    var path = t.uri;
    var mime = '';
    _Streamer? stream;
    try {
      if (_isRemote(t.uri)) {
        final cached = await _cachedFile(Uri.parse(t.uri));
        if (cached != null) {
          path = cached;
        } else {
          stream = await _tryStream(t, gen);
          if (stream != null) {
            path = stream.path;
            mime = stream.mime;
          } else {
            path = await _resolve(t, (frac) {
              if (gen != _gen) return;
              _bufferedMs = null;
              _emit();
            });
          }
        }
      }
    } catch (e) {
      await stream?.close();
      await old?.close();
      if (gen != _gen || (e is PlatformException && e.code == 'abort')) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      _state = ProcessingStateMessage.idle;
      _emit();
      throw PlatformException(code: 'source', message: '$e');
    }
    if (gen != _gen) {
      await stream?.close();
      await old?.close();
      throw PlatformException(code: 'abort', message: 'Loading interrupted');
    }
    final Map<Object?, Object?>? reply;
    // While the C side opens the file it may wait for bytes (a long book's
    // index is read in pieces); something has to keep feeding it meanwhile.
    var pumping = false;
    final pump = stream == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 150), (_) async {
            if (pumping) return;
            pumping = true;
            try {
              final r = await _c('poll');
              if (r != null) {
                stream!.update(
                    rd: (r['rd'] as num?)?.toInt() ?? 0,
                    stall: ((r['stall'] as num?)?.toInt() ?? 0) != 0,
                    want: (r['want'] as num?)?.toInt() ?? 0);
              }
            } catch (_) {
            } finally {
              pumping = false;
            }
          });
    if (stream != null) {
      stream.attach((s, e) {
        unawaited(_c('ranges', {'s': s, 'e': e}).then<void>((_) {}, onError: (_) {}));
      });
    }
    try {
      reply = await _c('setSource', {
        'url': path,
        'mime': mime,
        if (stream != null) 'total': stream.total,
        if (stream != null) 'head': stream.contiguous,
      });
    } catch (e) {
      pump?.cancel();
      await stream?.close();
      await old?.close();
      rethrow;
    }
    pump?.cancel();
    await old?.close(); // the C player has let go of the old file by now
    if (stream != null) _stream = stream;
    final fileDur = (reply?['duration_ms'] as num?)?.toInt();
    final startMs = t.clipStart?.inMilliseconds ?? 0;
    final endMs = t.clipEnd?.inMilliseconds ?? fileDur;
    _durMs = endMs == null ? null : (endMs - startMs).clamp(0, 1 << 40);
    await _c('setVolume', {'volume': _volume});
    final seekTo = startMs + start.inMilliseconds;
    if (seekTo > 0) await _c('seek', {'ms': seekTo});
    _posMs = start.inMilliseconds;
    _cState = 1;
    _cComplete = ((await _c('poll'))?['complete'] as num?)?.toInt() ?? 0;
    _bufferedMs = _durMs;
    _state = ProcessingStateMessage.ready;
    _emit();
    _timer ??= Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  // Starts a ranged download and waits until the front of the file, the part
  // the player has to read before it can start, is on the card. Null when this
  // source cannot be streamed (the caller downloads it whole instead).
  Future<_Streamer?> _tryStream(_Track t, int gen) async {
    final u = Uri.parse(t.uri);
    final dir = await _cacheDir();
    final s = _Streamer(u, t.headers, '${dir.path}/${_key(u)}');
    try {
      if (!await s.begin()) {
        await s.close();
        return null;
      }
      await s.waitHave(s.total < 16 ? s.total : 16, null);
      final b = await s.readHead(16);
      final mp3 = b.length >= 3 &&
          ((b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) ||
              (b[0] == 0xff && (b[1] & 0xe0) == 0xe0));
      final mp4 = b.length >= 8 &&
          b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70;
      int headEnd;
      if (mp3) {
        headEnd = 256 * 1024;
        if (b.length >= 10 && b[0] == 0x49) {
          final id3 = 10 +
              ((b[6] & 0x7f) << 21 | (b[7] & 0x7f) << 14 | (b[8] & 0x7f) << 7 | (b[9] & 0x7f));
          if (id3 + 128 * 1024 > headEnd) headEnd = id3 + 128 * 1024;
        }
      } else if (mp4) {
        headEnd = await _mp4HeadEnd(s, gen);
      } else {
        headEnd = -1;
      }
      if (headEnd < 0) {
        await s.close();
        return null;
      }
      if (headEnd > s.total) headEnd = s.total;
      await s.waitHave(headEnd, (frac) {
        if (gen != _gen) return;
        _bufferedMs = null;
        _emit();
      });
      if (gen != _gen) {
        await s.close();
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      return s;
    } catch (e) {
      await s.close();
      if (e is PlatformException) rethrow;
      print('just_audio_vita: not streaming ${u.path}: $e');
      if (s.total > 150 * 1024 * 1024) {
        // Downloading a book this size whole would take far longer than the
        // wait it is meant to save; say what went wrong instead.
        throw PlatformException(code: 'source', message: 'Streaming failed: $e');
      }
      return null;
    }
  }

  // Where the MP4's index (moov) ends, or -1 when the audio comes first and
  // the index after it: reading that needs the end of the file first.
  Future<int> _mp4HeadEnd(_Streamer s, int gen) async {
    var need = 64 * 1024;
    for (var round = 0; round < 8; round++) {
      if (need > s.total) need = s.total;
      await s.waitHave(need, null);
      final b = await s.readHead(need);
      var off = 0;
      var more = false;
      for (var guard = 0; guard < 32; guard++) {
        if (off + 16 > b.length) {
          if (off >= s.total) return -1;
          need = off + 64 * 1024; // the next box header is past what was read
          more = true;
          break;
        }
        var size = (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];
        final type = String.fromCharCodes(b.sublist(off + 4, off + 8));
        if (size == 1) {
          size = 0;
          for (var k = 0; k < 8; k++) {
            size = (size << 8) | b[off + 8 + k];
          }
        } else if (size == 0) {
          size = s.total - off;
        }
        // The index itself is read as it is needed (a long book's is megabytes),
        // so only its start has to be there; the player asks for the rest.
        if (type == 'moov') return off + 256 * 1024 < off + size ? off + 256 * 1024 : off + size;
        if (type == 'mdat') return -1;
        if (size < 8) return -1;
        off += size;
      }
      if (!more) return -1;
      if (need > 4 * 1024 * 1024) return -1;
    }
    return -1;
  }

  // ---- download cache -----------------------------------------------------

  static bool _isRemote(String u) =>
      u.startsWith('http://') || u.startsWith('https://');
  static final _inFlight = <String, Future<String>>{};
  static const _keepFiles = 3; // files kept in the cache, most recent first

  static String _key(Uri u) {
    var h = 0x811c9dc5;
    for (final b in '${u.host}${u.path}'.codeUnits) {
      h = ((h ^ b) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  static String _extFor(String? contentType, Uri u) {
    final ct = (contentType ?? '').toLowerCase();
    if (ct.contains('mpeg') || ct.contains('mp3')) return 'mp3';
    if (ct.contains('mp4') || ct.contains('m4a') || ct.contains('m4b') ||
        ct.contains('aac')) {
      return 'm4a';
    }
    if (ct.contains('wav')) return 'wav';
    final last = u.pathSegments.isEmpty ? '' : u.pathSegments.last;
    final dot = last.lastIndexOf('.');
    if (dot > 0 && last.length - dot <= 5) return last.substring(dot + 1).toLowerCase();
    return 'bin';
  }

  static bool _cleaned = false;
  static Future<Directory> _cacheDir() async {
    final dir = Directory('${Directory.systemTemp.path}/just_audio_vita');
    await dir.create(recursive: true);
    if (!_cleaned) {
      _cleaned = true; // half-filled files from an earlier run are of no use
      await for (final e in dir.list()) {
        if (e is File && e.path.endsWith('.part')) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    }
    return dir;
  }

  // A finished file for this URL, whatever its extension.
  static Future<String?> _cachedFile(Uri u) async {
    final dir = await _cacheDir();
    final key = _key(u);
    await for (final e in dir.list()) {
      final name = e.path.split('/').last;
      if (e is File && name.startsWith('$key.') && !name.endsWith('.part')) {
        return e.path;
      }
    }
    return null;
  }

  Future<String> _resolve(_Track t, void Function(double?) progress) {
    if (!_isRemote(t.uri)) return Future.value(t.uri);
    final u = Uri.parse(t.uri);
    final key = _key(u);
    return _inFlight.putIfAbsent(key, () {
      final f = _download(t, u, key, progress);
      f.whenComplete(() => _inFlight.remove(key));
      return f;
    });
  }

  Future<String> _download(
      _Track t, Uri u, String key, void Function(double?) progress) async {
    final dir = await _cacheDir();
    final have = await _cachedFile(u);
    if (have != null) return have;
    final client = HttpClient();
    try {
      final req = await client.getUrl(u);
      req.followRedirects = true;
      t.headers?.forEach(req.headers.set);
      final resp = await req.close();
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        throw HttpException('HTTP ${resp.statusCode}', uri: u);
      }
      final ext = _extFor(resp.headers.contentType?.mimeType, u);
      final part = File('${dir.path}/$key.$ext.part');
      final sink = part.openWrite();
      final total = resp.contentLength;
      var got = 0;
      var lastTick = DateTime.now();
      await for (final chunk in resp) {
        sink.add(chunk);
        got += chunk.length;
        if (DateTime.now().difference(lastTick).inMilliseconds > 1000) {
          lastTick = DateTime.now();
          progress(total > 0 ? got / total : null);
        }
      }
      await sink.flush();
      await sink.close();
      final done = await part.rename('${dir.path}/$key.$ext');
      await _evictCache(dir);
      return done.path;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _evictCache(Directory dir) async {
    try {
      final files = <File>[];
      await for (final e in dir.list()) {
        if (e is File && !e.path.endsWith('.part')) files.add(e);
      }
      files.sort((a, b) =>
          b.statSync().modified.compareTo(a.statSync().modified));
      for (final f in files.skip(_keepFiles)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  // ---- polling ------------------------------------------------------------

  Future<void> _tick() async {
    if (_polling || _tracks.isEmpty || _events.isClosed) return;
    if (_state == ProcessingStateMessage.idle ||
        _state == ProcessingStateMessage.loading ||
        (_state == ProcessingStateMessage.buffering && _stream == null)) {
      return;
    }
    if (!_playing && _state != ProcessingStateMessage.ready) return;
    _polling = true;
    try {
      final r = await _c('poll');
      if (r == null) return;
      final t = _tracks[_index];
      final startMs = t.clipStart?.inMilliseconds ?? 0;
      _cState = (r['state'] as num?)?.toInt() ?? _cState;
      final pos = (r['pos'] as num?)?.toInt() ?? 0;
      _posMs = (pos - startMs).clamp(0, 1 << 40);
      final fileDur = (r['dur'] as num?)?.toInt();
      if (fileDur != null && t.clipEnd == null && _durMs != fileDur - startMs) {
        _durMs = fileDur - startMs;
        _bufferedMs = _durMs;
        _emit();
      }
      final st = _stream;
      if (st != null) {
        final stall = ((r['stall'] as num?)?.toInt() ?? 0) != 0;
        st.lastRd = (r['rd'] as num?)?.toInt() ?? st.lastRd;
        st.update(
            rd: st.lastRd,
            stall: stall,
            want: (r['want'] as num?)?.toInt() ?? 0);
        if (stall != _stalled) {
          _stalled = stall;
          _state = stall
              ? ProcessingStateMessage.buffering
              : ProcessingStateMessage.ready;
          _emit();
        }
      }
      final err = (r['err'] as num?)?.toInt() ?? 0;
      if (err != 0 && err != _cErr) {
        _cErr = err;
        _emitError('vita_audio',
            '${r['err_what']}: 0x${(err & 0xffffffff).toRadixString(16)}');
      }
      final complete = (r['complete'] as num?)?.toInt() ?? 0;
      final clipDone = t.clipEnd != null &&
          _playing &&
          pos >= t.clipEnd!.inMilliseconds;
      if ((complete != _cComplete || clipDone) && !_handlingEnd) {
        _cComplete = complete;
        _handlingEnd = true;
        try {
          await _onTrackEnd();
        } finally {
          _handlingEnd = false;
        }
      } else if (_playing &&
          DateTime.now().difference(_lastEmit).inSeconds >= 5) {
        _emit(); // keep just_audio's extrapolated position honest
      }
    } catch (_) {
      // A missed poll is harmless; the next one answers.
    } finally {
      _polling = false;
    }
  }

  Future<void> _onTrackEnd() async {
    if (_loop == LoopModeMessage.one) {
      await _switchTo(_index, Duration.zero, autoplay: _playing);
      return;
    }
    final next = _index + 1 < _tracks.length
        ? _index + 1
        : (_loop == LoopModeMessage.all ? 0 : -1);
    if (next < 0) {
      await _c('pause');
      _posMs = _durMs ?? _posMs;
      _state = ProcessingStateMessage.completed;
      _finishPlay();
      _emit();
      return;
    }
    await _switchTo(next, Duration.zero, autoplay: _playing);
  }

  Future<void> _switchTo(int i, Duration pos, {required bool autoplay}) async {
    final gen = ++_gen;
    await _openTrack(i, pos, gen);
    if (autoplay && gen == _gen) {
      await _c('resume');
      _emit();
    }
  }

  // ---- transport ----------------------------------------------------------

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    if (_tracks.isEmpty) return PlayResponse();
    _playing = true;
    if (_state == ProcessingStateMessage.completed) {
      await _switchTo(0, Duration.zero, autoplay: false);
    }
    final completer = Completer<void>();
    _play = completer;
    try {
      await _c('resume');
    } catch (e) {
      _finishPlay();
      rethrow;
    }
    _emit();
    await completer.future;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playing = false;
    try {
      await _c('pause');
    } catch (_) {}
    _finishPlay();
    _emit();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (_tracks.isEmpty) return SeekResponse();
    final i = (request.index ?? _index).clamp(0, _tracks.length - 1);
    final pos = request.position ?? Duration.zero;
    if (i != _index || _cState == _cCompleted ||
        _state == ProcessingStateMessage.completed) {
      await _switchTo(i, pos, autoplay: _playing);
    } else {
      final startMs = _tracks[i].clipStart?.inMilliseconds ?? 0;
      await _c('seek', {'ms': startMs + pos.inMilliseconds});
      _posMs = pos.inMilliseconds;
      _emit();
    }
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    _volume = request.volume;
    await _c('setVolume', {'volume': request.volume});
    return SetVolumeResponse();
  }

  // Speed is Sonic's time-stretch in the C player: pitch stays put.
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    await _c('setSpeed', {'milli': (request.speed * 1000).round()});
    return SetSpeedResponse();
  }

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    _loop = request.loopMode;
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();

  // ---- playlist edits -----------------------------------------------------

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    if (request.id == _rootId) {
      final add = <_Track>[];
      for (final c in request.children) {
        _flatten(c, add);
      }
      final at = request.index.clamp(0, _tracks.length);
      _tracks.insertAll(at, add);
      if (at <= _index && _tracks.length > add.length) _index += add.length;
      _emit();
    }
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    if (request.id == _rootId) {
      final start = request.startIndex.clamp(0, _tracks.length);
      final end = request.endIndex.clamp(start, _tracks.length);
      final removedCurrent = _index >= start && _index < end;
      _tracks.removeRange(start, end);
      if (_tracks.isEmpty) {
        await _c('release');
        _index = 0;
        _state = ProcessingStateMessage.idle;
        _finishPlay();
      } else if (removedCurrent) {
        _index = start.clamp(0, _tracks.length - 1);
        await _switchTo(_index, Duration.zero, autoplay: _playing);
      } else if (_index >= end) {
        _index -= end - start;
      }
      _emit();
    }
    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
      ConcatenatingMoveRequest request) async {
    if (request.id == _rootId) {
      final from = request.currentIndex.clamp(0, _tracks.length - 1);
      final to = request.newIndex.clamp(0, _tracks.length - 1);
      final t = _tracks.removeAt(from);
      _tracks.insert(to, t);
      if (_index == from) {
        _index = to;
      } else if (from < _index && to >= _index) {
        _index -= 1;
      } else if (from > _index && to <= _index) {
        _index += 1;
      }
      _emit();
    }
    return ConcatenatingMoveResponse();
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await shutdown();
    return DisposeResponse();
  }
}


// A file on the card that a ranged download fills while the player reads it.
class _Streamer {
  _Streamer(this.uri, this.headers, this.base);

  final Uri uri;
  final Map<String, String>? headers;
  final String base;
  String get path => '$base.part';

  int total = 0;
  String mime = '';
  int lastRd = 0;

  static const _ahead = 4 * 1024 * 1024; // bytes kept ready past the read point
  final _have = <List<int>>[]; // sorted, merged [start, end)
  RandomAccessFile? _raf;
  HttpClient? _client;
  int _run = 0;
  int _need = 0;
  int _runPos = -1;
  bool _fetching = false;
  bool _closed = false;
  DateTime _retryAt = DateTime.fromMillisecondsSinceEpoch(0);
  void Function(int, int)? _out;

  /// Bytes in the file from the start, in one piece.
  int get contiguous => _have.isNotEmpty && _have[0][0] == 0 ? _have[0][1] : 0;

  /// The end of the stretch that holds [at], or [at] if nothing there yet.
  int endFrom(int at) {
    for (final iv in _have) {
      if (iv[0] <= at && iv[1] > at) return iv[1];
    }
    return at;
  }

  bool get _complete =>
      total > 0 && _have.length == 1 && _have[0][0] == 0 && _have[0][1] >= total;

  void _add(int s, int e) {
    if (e <= s) return;
    var ns = s, ne = e;
    _have.removeWhere((iv) {
      if (iv[1] < ns || iv[0] > ne) return false;
      if (iv[0] < ns) ns = iv[0];
      if (iv[1] > ne) ne = iv[1];
      return true;
    });
    _have.add([ns, ne]);
    _have.sort((a, b) => a[0].compareTo(b[0]));
  }

  int _firstGap(int from) {
    var at = from;
    for (final iv in _have) {
      if (iv[0] <= at && iv[1] > at) at = iv[1];
    }
    return at;
  }

  int _limitAfter(int from) {
    for (final iv in _have) {
      if (iv[0] > from) return iv[0];
    }
    return total;
  }

  Future<void> _wlock = Future<void>.value();
  Future<T> _locked<T>(Future<T> Function() f) {
    final prev = _wlock;
    final done = Completer<void>();
    _wlock = done.future;
    return prev.then((_) => f()).whenComplete(done.complete);
  }

  void _headers(HttpClientRequest req) {
    headers?.forEach(req.headers.set);
  }

  /// The first request, from byte 0. False when the server will not do ranges.
  Future<bool> begin() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    _client = client;
    final req = await client.getUrl(uri);
    _headers(req);
    req.headers.set('Range', 'bytes=0-');
    req.followRedirects = true;
    final resp = await req.close();
    final m = RegExp(r'/(\d+)$').firstMatch(resp.headers.value('content-range') ?? '');
    final size = m == null ? -1 : int.parse(m.group(1)!);
    if (resp.statusCode != 206 || size <= 0 || size > 0x7fffffff) {
      client.close(force: true); // a full-file answer would be the whole book
      _client = null;
      return false;
    }
    total = size;
    mime = resp.headers.contentType?.mimeType ?? '';
    _raf = await File(path).open(mode: FileMode.write);
    final run = ++_run;
    _fetching = true;
    _runPos = 0;
    unawaited(_consume(run, client, resp, 0, _limitAfter(0)));
    return true;
  }

  void attach(void Function(int, int) out) {
    _out = out;
    for (final iv in _have) {
      out(iv[0], iv[1]);
    }
  }

  Future<void> waitHave(int end, void Function(double?)? progress) async {
    final until = DateTime.now().add(const Duration(seconds: 90));
    var lastProgress = DateTime.now();
    while (contiguous < end) {
      if (_closed) {
        throw PlatformException(code: 'abort', message: 'Closed');
      }
      if (DateTime.now().isAfter(until)) {
        throw TimeoutException('waiting for the first bytes');
      }
      if (progress != null &&
          DateTime.now().difference(lastProgress).inMilliseconds > 1000) {
        lastProgress = DateTime.now();
        progress(total > 0 ? contiguous / end : null);
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  Future<List<int>> readHead(int n) async {
    final f = await File(path).open();
    try {
      return await f.read(n);
    } finally {
      await f.close();
    }
  }

  Future<void> _consume(int run, HttpClient client, HttpClientResponse resp,
      int from, int limit) async {
    var pos = from;
    var pend = from;
    var last = DateTime.now();
    try {
      await for (final chunk in resp) {
        if (run != _run || _closed) break;
        var data = chunk;
        if (pos + data.length > total) data = data.sublist(0, total - pos);
        final at = pos;
        // One writer at a time, and only for the request that is still wanted:
        // the file has a single position, so two requests writing at once (an
        // old one finishing while a restarted one begins) would put bytes at
        // the wrong offsets.
        final wrote = await _locked(() async {
          if (run != _run || _closed) return false;
          final raf = _raf;
          if (raf == null) return false;
          await raf.setPosition(at);
          await raf.writeFrom(data);
          _add(at, at + data.length);
          return true;
        });
        if (!wrote) break;
        pos += data.length;
        _runPos = pos;
        final now = DateTime.now();
        if (pos - pend >= 262144 || now.difference(last).inMilliseconds > 700) {
          _out?.call(pend, pos);
          pend = pos;
          last = now;
        }
        if (pos >= limit || pos >= total) break;
        // Far enough ahead of the player: stop reading, and the socket backs up.
        while (run == _run && !_closed && pos > _need + _ahead) {
          if (pos > pend) {
            _out?.call(pend, pos);
            pend = pos;
          }
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      if (pos > pend && run == _run && !_closed) _out?.call(pend, pos);
    } catch (e) {
      if (run == _run && !_closed) {
        _retryAt = DateTime.now().add(const Duration(seconds: 3));
        print('just_audio_vita: stream read: $e');
      }
    } finally {
      client.close(force: true);
      if (identical(_client, client)) _client = null;
      if (run == _run) _fetching = false;
    }
  }

  Future<void> _request(int run, int from) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
    _client = client;
    try {
      final req = await client.getUrl(uri);
      _headers(req);
      req.headers.set('Range', 'bytes=$from-');
      req.followRedirects = true;
      final resp = await req.close();
      if (run != _run || _closed) {
        client.close(force: true);
        return;
      }
      if (resp.statusCode != 206) throw HttpException('HTTP ${resp.statusCode}');
      await _consume(run, client, resp, from, _limitAfter(from));
    } catch (e) {
      client.close(force: true);
      if (run == _run && !_closed) {
        _fetching = false;
        _retryAt = DateTime.now().add(const Duration(seconds: 3));
        print('just_audio_vita: stream request: $e');
      }
    }
  }

  void _startRun(int from) {
    final run = ++_run;
    _client?.close(force: true);
    _client = null;
    _fetching = true;
    _runPos = from;
    unawaited(_request(run, from));
  }

  /// Called with the C player's progress, a few times a second.
  void update({required int rd, required bool stall, required int want}) {
    if (_closed || total <= 0) return;
    _need = stall ? want : rd;
    if (stall) {
      // The C side keeps a short table of ready ranges; if it lost the one it
      // is waiting for, tell it again.
      for (final iv in _have) {
        if (iv[0] <= want && iv[1] > want) {
          _out?.call(iv[0], iv[1]);
          break;
        }
      }
    }
    final gap = _firstGap(_need);
    if (gap >= total) return; // everything from here to the end is in
    if (gap > _need + _ahead) return; // far enough ahead
    // The running request supplies it: it is at the gap, or a short way short of it.
    if (_fetching && gap >= _runPos && gap - _runPos < 3 * 1024 * 1024) return;
    if (DateTime.now().isBefore(_retryAt)) return;
    _startRun(gap);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _run++;
    _client?.close(force: true);
    _client = null;
    final done = _complete;
    try {
      await _raf?.close();
    } catch (_) {}
    _raf = null;
    try {
      if (done) {
        await File(path).rename('$base.${_VitaPlayer._extFor(mime, uri)}');
        await _VitaPlayer._evictCache(File(path).parent);
      } else {
        await File(path).delete();
      }
    } catch (_) {}
  }
}
