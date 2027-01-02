import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import 'desktop.dart';

/// Connects the [AudioPlayer] to Android's lock-screen / notification media banner.
class SpotAudioHandler extends BaseAudioHandler {
  SpotAudioHandler() {
    player.playbackEventStream.listen((_) => _broadcastState());
    player.playerStateStream.listen((_) => _broadcastState());
    player.shuffleModeEnabledStream.listen((_) => _broadcastState());
    player.sequenceStateStream.listen((state) {
      final item = state.currentSource?.tag as MediaItem?;
      if (item != null) mediaItem.add(item);
      _broadcastState();
    });
  }

  // On Android the login header goes straight from the native player to the
  // server. libmpv drops it on trimmed songs, so Windows uses a local proxy.
  final player = AudioPlayer(useProxyForRequestHeaders: isWindows);

  static const _toggleShuffle = 'toggle_shuffle';

  void _broadcastState() {
    final playing = player.playing;
    final shuffle = player.shuffleModeEnabled;
    final shuffleControl = MediaControl.custom(
      androidIcon: shuffle
          ? 'drawable/ic_shuffle_on'
          : 'drawable/ic_shuffle_off',
      label: shuffle ? 'Shuffle on' : 'Shuffle off',
      name: _toggleShuffle,
    );
    final controls = <MediaControl>[
      MediaControl.skipToPrevious,
      playing ? MediaControl.pause : MediaControl.play,
      MediaControl.skipToNext,
      shuffleControl,
    ];
    playbackState.add(
      playbackState.value.copyWith(
        controls: controls,
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: switch (player.processingState) {
          ProcessingState.idle => AudioProcessingState.idle,
          ProcessingState.loading => AudioProcessingState.loading,
          ProcessingState.buffering => AudioProcessingState.buffering,
          ProcessingState.ready => AudioProcessingState.ready,
          ProcessingState.completed => AudioProcessingState.completed,
        },
        playing: playing,
        updatePosition: player.position,
        bufferedPosition: player.bufferedPosition,
        speed: player.speed,
        queueIndex: player.currentIndex,
        shuffleMode: shuffle
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
      ),
    );
  }

  @override
  Future<void> play() => player.play();

  @override
  Future<void> pause() => player.pause();

  @override
  Future<void> seek(Duration position) => player.seek(position);

  @override
  Future<void> skipToPrevious() => player.seekToPrevious();

  @override
  Future<void> skipToNext() => player.seekToNext();

  @override
  Future<void> stop() async {
    await player.stop();
    await super.stop();
  }

  @override
  Future<void> onTaskRemoved() async {
    // Pause first so LibraryPage saves the exact playback position, then stop
    // playback and dismiss the notification.
    await player.pause();
    await stop();
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == _toggleShuffle) {
      final enable = !player.shuffleModeEnabled;
      if (enable) await player.shuffle();
      await player.setShuffleModeEnabled(enable);
    }
  }
}
