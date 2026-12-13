// just_audio on the PS Vita.
//
// The console half is vita/just_audio.c, this package's own copy of the C
// player (MP3 through sceAudiodec, AAC/M4A/M4B through sceAvPlayer), driven
// over the `vita/just_audio` channel. This file is the rest: a playlist (just_audio's concatenated and
// clipped sources), and a download-then-play cache for network sources.
//
// Limits of this first version, all marked where they apply:
//   * network sources are downloaded to the card before playing, one track
//     at a time, the next track in the background;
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
    await _events.close();
  }

  // ---- events -------------------------------------------------------------

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit() {
    if (_events.isClosed) return;
    _lastEmit = DateTime.now();
    final dur = _durMs;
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
    _state =
        loading ? ProcessingStateMessage.loading : ProcessingStateMessage.buffering;
    _emit();
    final t = _tracks[i];
    final String path;
    try {
      path = await _resolve(t, (frac) {
        if (gen != _gen) return;
        _bufferedMs = null;
        _emit();
      });
    } catch (e) {
      if (gen != _gen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      _state = ProcessingStateMessage.idle;
      _emit();
      throw PlatformException(code: 'source', message: '$e');
    }
    if (gen != _gen) {
      throw PlatformException(code: 'abort', message: 'Loading interrupted');
    }
    final reply = await _c('setSource', {'url': path, 'mime': ''});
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
    _prefetch(i + 1);
    _timer ??= Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  void _prefetch(int i) {
    if (i >= _tracks.length) return;
    final t = _tracks[i];
    if (!_isRemote(t.uri)) return;
    unawaited(_resolve(t, (_) {}).catchError((_) => ''));
  }

  // ---- download cache -----------------------------------------------------

  static bool _isRemote(String u) =>
      u.startsWith('http://') || u.startsWith('https://');
  static final _inFlight = <String, Future<String>>{};
  static const _keep = 3; // files kept in the cache, most recent first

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
    final dir = Directory('${Directory.systemTemp.path}/just_audio_vita');
    await dir.create(recursive: true);
    // A finished file for this URL, whatever its extension.
    await for (final e in dir.list()) {
      final name = e.path.split('/').last;
      if (e is File && name.startsWith('$key.') && !name.endsWith('.part')) {
        return e.path;
      }
    }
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
      await _evict(dir, keepKey: key);
      return done.path;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _evict(Directory dir, {required String keepKey}) async {
    try {
      final files = <File>[];
      await for (final e in dir.list()) {
        if (e is File && !e.path.endsWith('.part')) files.add(e);
      }
      files.sort((a, b) =>
          b.statSync().modified.compareTo(a.statSync().modified));
      for (final f in files.skip(_keep)) {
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
        _state == ProcessingStateMessage.buffering) {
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

  // The console plays at 1.0 only. These are accepted so just_audio's own
  // state stays consistent; nothing changes in the sound. (Time-stretching
  // is the next piece of work.)
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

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
