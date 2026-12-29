import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// Plays audio on Windows with libmpv.
void initWindowsAudio() {
  JustAudioMediaKit.title = 'Vibify';
  JustAudioMediaKit.ensureInitialized(linux: false);
  JustAudioPlatform.instance = _ShufflingPlatform(JustAudioPlatform.instance);
}

/// Adds shuffle to the libmpv backend, which has no way to follow a shuffle
/// order: its playlist is rearranged to match, and positions in it are
/// translated back to the app's song numbers.
class _ShufflingPlatform extends JustAudioPlatform {
  _ShufflingPlatform(this._inner);

  final JustAudioPlatform _inner;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _ShufflingPlayer(await _inner.init(request));

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) =>
      _inner.disposePlayer(request);

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) => _inner.disposeAllPlayers(request);
}

class _ShufflingPlayer extends AudioPlayerPlatform {
  _ShufflingPlayer(this._inner) : super(_inner.id) {
    _inner.playbackEventMessageStream.listen((event) {
      _last = event;
      if (!_moving) _events.add(_translate(event));
    });
  }

  final AudioPlayerPlatform _inner;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  PlaybackEventMessage? _last;

  String _playlistId = '';
  bool _shuffle = false;
  bool _moving = false;
  bool _playing = false;

  /// The order to play in while shuffling.
  List<int> _order = [];

  /// The app's song number at each position of the libmpv playlist.
  List<int> _native = [];

  Future<void> _arranging = Future.value();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream =>
      _inner.playerDataMessageStream;

  int? _toApp(int? index) =>
      index != null && index >= 0 && index < _native.length
      ? _native[index]
      : index;

  int _toNative(int index) {
    final found = _native.indexOf(index);
    return found < 0 ? index : found;
  }

  PlaybackEventMessage _translate(
    PlaybackEventMessage e, {
    int? index,
    Duration? position,
  }) => PlaybackEventMessage(
    processingState: e.processingState,
    updateTime: e.updateTime,
    updatePosition: position ?? e.updatePosition,
    bufferedPosition: e.bufferedPosition,
    duration: e.duration,
    icyMetadata: e.icyMetadata,
    currentIndex: index ?? _toApp(e.currentIndex),
    androidAudioSessionId: e.androidAudioSessionId,
    errorCode: e.errorCode,
    errorMessage: e.errorMessage,
  );

  List<int> _wanted(int length) => _shuffle && _order.length == length
      ? List.of(_order)
      : List.generate(length, (i) => i);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final source = request.audioSourceMessage;
    if (source is! ConcatenatingAudioSourceMessage) {
      _native = [];
      return _load(request);
    }
    _playlistId = source.id;
    _order = List.of(source.shuffleOrder);
    _native = _wanted(source.children.length);
    return _load(
      LoadRequest(
        audioSourceMessage: ConcatenatingAudioSourceMessage(
          id: source.id,
          children: [for (final i in _native) source.children[i]],
          useLazyPreparation: source.useLazyPreparation,
          shuffleOrder: source.shuffleOrder,
        ),
        initialPosition: request.initialPosition,
        initialIndex: _toNative(request.initialIndex ?? 0),
      ),
    );
  }

  /// The plugin never finishes loading a song that can't be opened, such as one
  /// deleted on another device, so fail when it reports the error.
  Future<LoadResponse> _load(LoadRequest request) async {
    final failed = Completer<LoadResponse>();
    final errors = _inner.playbackEventMessageStream.listen((event) {
      if (event.errorCode != null && !failed.isCompleted) {
        failed.completeError(
          PlatformException(
            code: '${event.errorCode}',
            message: event.errorMessage,
          ),
        );
      }
    });
    try {
      return await Future.any([_inner.load(request), failed.future]);
    } finally {
      unawaited(errors.cancel());
    }
  }

  /// Moves the songs in libmpv's playlist into the order they should play in,
  /// without interrupting the one that is playing.
  Future<void> _arrange() => _arranging = _arranging.then((_) async {
    final target = _wanted(_native.length);
    if (listEquals(target, _native)) return;
    final before = _last;
    final current = _toApp(before?.currentIndex);
    _moving = true;
    try {
      for (var i = 0; i < target.length; i++) {
        final from = _native.indexOf(target[i], i);
        if (from == i) continue;
        await _inner.concatenatingMove(
          ConcatenatingMoveRequest(
            id: _playlistId,
            currentIndex: from,
            newIndex: i,
            shuffleOrder: const [],
          ),
        );
        _native.insert(i, _native.removeAt(from));
      }
      if (before == null || current == null) return;
      final index = _toNative(current);
      // libmpv reports the song's new place in the list a moment later, which
      // makes the plugin think it has started again from the beginning.
      for (var n = 0; n < 50 && _last?.currentIndex != index; n++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (_playing) {
        _events.add(_translate(_last!, index: current));
      } else {
        // Nothing else reports the position while paused.
        await _inner.seek(SeekRequest(position: before.updatePosition));
      }
    } finally {
      _moving = false;
    }
  });

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async {
    _shuffle = request.shuffleMode != ShuffleModeMessage.none;
    await _arrange();
    return SetShuffleModeResponse();
  }

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async {
    final source = request.audioSourceMessage;
    if (source is ConcatenatingAudioSourceMessage) {
      _order = List.of(source.shuffleOrder);
      await _arrange();
    }
    return SetShuffleOrderResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    await _arranging;
    final index = request.index;
    return _inner.seek(
      SeekRequest(
        position: request.position,
        index: index == null ? null : _toNative(index),
      ),
    );
  }

  @override
  Future<PlayResponse> play(PlayRequest request) {
    _playing = true;
    return _inner.play(request);
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) {
    _playing = false;
    return _inner.pause(request);
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) =>
      _inner.setVolume(request);

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) =>
      _inner.setSpeed(request);

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) =>
      _inner.setPitch(request);

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) =>
      _inner.setLoopMode(request);
}
