// just_audio on the PS Vita.
//
// The console half is vita/just_audio.c: software decoding (minimp3, Helix
// AAC through ABSvita's MP4 demuxer), Sonic for speed, a 1024-frame
// sceAudioOut port at the track's own rate and channel count, and for URLs an
// HTTPS client of its own (mbedTLS) with a ring buffer and an index cache, as
// ABSvita has. This file is the playlist (just_audio's concatenated and
// clipped sources) and the polling that turns the C player's state into
// just_audio's events, over the `vita/just_audio` channel.
//
// Limits: pitch and skip-silence are accepted and ignored; shuffle is ignored;
// loop one and loop all work.
import 'dart:async';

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
  bool _stalled = false;
  bool _opening = false;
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

  static String _headerLines(Map<String, String>? h) {
    if (h == null || h.isEmpty) return '';
    return h.entries.map((e) => '${e.key}: ${e.value}').join('\n');
  }

  // Opens track [i], leaves the C player prepared at [start] within it. The
  // C side does the work (a file on the card, or a URL streamed through its
  // own HTTPS client); this waits for it to say it is ready.
  Future<void> _openTrack(int i, Duration start, int gen,
      {bool loading = false}) async {
    _opening = true;
    try {
      _index = i;
      _posMs = 0;
      _durMs = null;
      _bufferedMs = 0;
      _stalled = false;
      _state = loading
          ? ProcessingStateMessage.loading
          : ProcessingStateMessage.buffering;
      _emit();
      final t = _tracks[i];
      final before = ((await _c('poll'))?['prepared'] as num?)?.toInt() ?? 0;
      await _c('setSource', {'url': t.uri, 'headers': _headerLines(t.headers)});
      final deadline = DateTime.now().add(const Duration(seconds: 120));
      Map<Object?, Object?>? r;
      while (true) {
        if (gen != _gen) {
          throw PlatformException(code: 'abort', message: 'Loading interrupted');
        }
        r = await _c('poll');
        if (((r?['opening'] as num?)?.toInt() ?? 0) == 0) break;
        if (DateTime.now().isAfter(deadline)) {
          throw PlatformException(code: 'source', message: 'Opening timed out');
        }
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      if (gen != _gen) {
        throw PlatformException(code: 'abort', message: 'Loading interrupted');
      }
      if (((r?['prepared'] as num?)?.toInt() ?? 0) == before) {
        _state = ProcessingStateMessage.idle;
        _emit();
        throw PlatformException(
            code: 'source', message: '${r?['err_what'] ?? 'Could not open'}');
      }
      final fileDur = (r?['dur'] as num?)?.toInt();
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
      _timer ??=
          Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
    } finally {
      _opening = false;
    }
  }

  // ---- polling ------------------------------------------------------------

  Future<void> _tick() async {
    if (_polling || _tracks.isEmpty || _events.isClosed) return;
    if (_opening ||
        _state == ProcessingStateMessage.idle ||
        _state == ProcessingStateMessage.loading) {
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
      // The C side says when the network cannot keep up.
      final stall = ((r['stall'] as num?)?.toInt() ?? 0) != 0 && _playing;
      if (stall != _stalled) {
        _stalled = stall;
        _state = stall
            ? ProcessingStateMessage.buffering
            : ProcessingStateMessage.ready;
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
