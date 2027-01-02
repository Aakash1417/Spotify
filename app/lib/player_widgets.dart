import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'desktop.dart';
import 'library_store.dart';
import 'player_route.dart';

/// Album art for a song, from this device once saved, or a music-note placeholder.
class CoverArt extends StatelessWidget {
  const CoverArt({
    super.key,
    required this.store,
    required this.songId,
    this.radius = 4,
  });

  final LibraryStore store;
  final int songId;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final song = store.song(songId);
    final file = song == null ? null : store.cover(song);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: scheme.surfaceContainerHighest,
            child: Center(
              child: Icon(Icons.music_note, color: scheme.onSurfaceVariant),
            ),
          ),
          // Without art, the placeholder stays visible.
          if (file != null)
            Image.file(
              file,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            )
          else if (song != null)
            Image.network(
              store.api.coverUri(song).toString(),
              headers: store.api.headers,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }
}

/// Square cover for a playlist: its own image if set, else a 2x2 collage of the
/// first four songs that have covers, or one cover if there are fewer.
class PlaylistCover extends StatelessWidget {
  const PlaylistCover({
    super.key,
    required this.store,
    required this.playlist,
    this.radius = 6,
  });

  final LibraryStore store;
  final Playlist playlist;
  final double radius;

  Widget _collage(ColorScheme scheme) {
    final ids = playlist.songIds
        .where((id) {
          final song = store.song(id);
          return song != null && !store.lacksCover(song);
        })
        .take(4)
        .toList();
    if (ids.isEmpty) {
      return ColoredBox(
        color: scheme.surfaceContainerHighest,
        child: Center(
          child: Icon(Icons.queue_music, color: scheme.onSurfaceVariant),
        ),
      );
    }
    if (ids.length < 4) {
      return CoverArt(store: store, songId: ids.first, radius: 0);
    }
    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              Expanded(
                child: CoverArt(store: store, songId: ids[0], radius: 0),
              ),
              Expanded(
                child: CoverArt(store: store, songId: ids[1], radius: 0),
              ),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Expanded(
                child: CoverArt(store: store, songId: ids[2], radius: 0),
              ),
              Expanded(
                child: CoverArt(store: store, songId: ids[3], radius: 0),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final file = store.playlistCover(playlist);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _collage(scheme),
          if (file != null)
            Image.file(
              file,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            )
          else if (playlist.coverVersion > 0)
            Image.network(
              store.api.playlistCoverUri(playlist).toString(),
              headers: store.api.headers,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }
}

/// Three green bars that bounce while [playing] and rest as quiet dots when paused.
class PlayingBars extends StatefulWidget {
  const PlayingBars({super.key, required this.playing});

  final bool playing;

  @override
  State<PlayingBars> createState() => _PlayingBarsState();
}

class _PlayingBarsState extends State<PlayingBars>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.playing) _controller.repeat();
  }

  @override
  void didUpdateWidget(PlayingBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.playing && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return SizedBox(
      width: 16,
      height: 14,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final t = _controller.value * 2 * math.pi;
          final heights = widget.playing
              ? [
                  4 + 9 * (0.5 + 0.5 * math.sin(t)),
                  4 + 9 * (0.5 + 0.5 * math.sin(t + 2.1)),
                  4 + 9 * (0.5 + 0.5 * math.sin(t + 4.2)),
                ]
              : const [3.0, 3.0, 3.0];
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final h in heights)
                Container(
                  width: 3,
                  height: h,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(1.5),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

String formatDuration(Duration d) {
  final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
  if (d.inHours == 0) return '${d.inMinutes}:$seconds';
  return '${d.inHours}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:$seconds';
}

/// The bar at the bottom of the library. Hidden until something is played.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key, required this.player, required this.store});

  final AudioPlayer player;
  final LibraryStore store;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SequenceState?>(
      stream: player.sequenceStateStream,
      builder: (context, snapshot) {
        final item = snapshot.data?.currentSource?.tag as MediaItem?;
        if (item == null) return const SizedBox.shrink();
        return Material(
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          child: SafeArea(
            top: false,
            child: ListTile(
              title: Text(
                item.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                item.artist ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              leading: SizedBox(
                width: 48,
                height: 48,
                child: CoverArt(store: store, songId: int.parse(item.id)),
              ),
              trailing: PlayPauseButton(player: player),
              onTap: () => Navigator.of(context).push(
                SwipeDownRoute(
                  builder: (_) => PlayerPage(player: player, store: store),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class PlayPauseButton extends StatelessWidget {
  const PlayPauseButton({
    super.key,
    required this.player,
    this.size = 32,
    this.filled = false,
  });

  final AudioPlayer player;
  final double size;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PlayerState>(
      stream: player.playerStateStream,
      builder: (context, snapshot) {
        final state = snapshot.data;
        final finished = state?.processingState == ProcessingState.completed;
        final playing = (state?.playing ?? false) && !finished;
        Future<void> toggle() async {
          if (playing) {
            await player.pause();
          } else {
            if (finished) await player.seek(Duration.zero, index: 0);
            await player.play();
          }
        }

        if (filled) {
          return IconButton.filled(
            tooltip: playing ? 'Pause' : 'Play',
            iconSize: size,
            style: IconButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.black,
              fixedSize: Size.square(size + 28),
            ),
            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
            onPressed: toggle,
          );
        }
        return IconButton(
          tooltip: playing ? 'Pause' : 'Play',
          iconSize: size,
          icon: Icon(playing ? Icons.pause : Icons.play_arrow),
          onPressed: toggle,
        );
      },
    );
  }
}

class PlayerPage extends StatelessWidget {
  const PlayerPage({super.key, required this.player, required this.store});

  final AudioPlayer player;
  final LibraryStore store;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: StreamBuilder<SequenceState?>(
            stream: player.sequenceStateStream,
            builder: (context, snapshot) {
              final state = snapshot.data;
              final item = state?.currentSource?.tag as MediaItem?;
              final shuffle = state?.shuffleModeEnabled ?? false;
              return Column(
                children: [
                  _PlayingFrom(name: item?.extras?['from'] as String?),
                  const Spacer(flex: 9),
                  Flexible(
                    flex: 128,
                    child: item == null
                        ? const SizedBox.shrink()
                        : AspectRatio(
                            aspectRatio: 1,
                            child: CoverArt(
                              store: store,
                              songId: int.parse(item.id),
                              radius: 12,
                            ),
                          ),
                  ),
                  const Spacer(flex: 9),
                  SizedBox(
                    height:
                        MediaQuery.textScalerOf(
                          context,
                        ).scale(theme.textTheme.headlineSmall?.fontSize ?? 24) *
                        (theme.textTheme.headlineSmall?.height ?? 1.33) *
                        2,
                    child: Center(
                      child: Text(
                        item?.title ?? '',
                        style: theme.textTheme.headlineSmall,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    item?.artist ?? '',
                    style: theme.textTheme.bodyLarge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 16),
                  SeekBar(
                    player: player,
                    fallbackDuration: item?.duration ?? Duration.zero,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      IconButton(
                        tooltip: 'Shuffle',
                        iconSize: 28,
                        isSelected: shuffle,
                        color: shuffle ? theme.colorScheme.primary : null,
                        icon: const Icon(Icons.shuffle),
                        onPressed: () async {
                          if (!shuffle) await player.shuffle();
                          await player.setShuffleModeEnabled(!shuffle);
                        },
                      ),
                      IconButton(
                        tooltip: 'Previous',
                        iconSize: 44,
                        icon: const Icon(Icons.skip_previous),
                        onPressed: player.seekToPrevious,
                      ),
                      PlayPauseButton(player: player, size: 40, filled: true),
                      IconButton(
                        tooltip: 'Next',
                        iconSize: 44,
                        icon: const Icon(Icons.skip_next),
                        onPressed: player.seekToNext,
                      ),
                      StreamBuilder<LoopMode>(
                        stream: player.loopModeStream,
                        builder: (context, loopSnapshot) {
                          final mode = loopSnapshot.data ?? player.loopMode;
                          final active = mode != LoopMode.off;
                          return IconButton(
                            tooltip: switch (mode) {
                              LoopMode.off => 'Repeat off',
                              LoopMode.all => 'Repeat all',
                              LoopMode.one => 'Repeat one',
                            },
                            iconSize: 28,
                            isSelected: active,
                            color: active ? theme.colorScheme.primary : null,
                            icon: Icon(
                              mode == LoopMode.one
                                  ? Icons.repeat_one
                                  : Icons.repeat,
                            ),
                            onPressed: () => player.setLoopMode(switch (mode) {
                              LoopMode.off => LoopMode.all,
                              LoopMode.all => LoopMode.one,
                              LoopMode.one => LoopMode.off,
                            }),
                          );
                        },
                      ),
                    ],
                  ),
                  // Phones have volume buttons.
                  if (isWindows) VolumeBar(player: player),
                  const Spacer(flex: 14),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class VolumeBar extends StatelessWidget {
  const VolumeBar({super.key, required this.player});

  final AudioPlayer player;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<double>(
      valueListenable: userVolume,
      builder: (context, volume, _) {
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(volume == 0 ? Icons.volume_off : Icons.volume_up, size: 20),
            SizedBox(
              width: 220,
              child: Slider(
                value: volume,
                onChanged: (v) => setUserVolume(player, v),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The top of the player: a close arrow, and the playlist the song came from.
class _PlayingFrom extends StatelessWidget {
  const _PlayingFrom({required this.name});

  final String? name;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        IconButton(
          tooltip: 'Close',
          iconSize: 32,
          icon: const Icon(Icons.keyboard_arrow_down),
          onPressed: () => Navigator.of(context).pop(),
        ),
        Expanded(
          child: Column(
            children: [
              Text('Playing from', style: text.bodySmall),
              Text(
                name ?? 'Your library',
                style: text.titleSmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        // Balances the arrow so the name stays centred.
        const SizedBox(width: 48),
      ],
    );
  }
}

class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.player,
    required this.fallbackDuration,
  });

  final AudioPlayer player;

  /// Shown until the player has worked out the duration itself.
  final Duration fallbackDuration;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: widget.player.positionStream,
      builder: (context, snapshot) {
        final duration = widget.player.duration ?? widget.fallbackDuration;
        final max = duration.inMilliseconds.toDouble();
        final position = (snapshot.data ?? Duration.zero).inMilliseconds;
        final value = (_dragging ?? position.toDouble()).clamp(0.0, max);
        return Column(
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              ),
              child: Slider(
                max: max,
                value: value,
                onChanged: max == 0
                    ? null
                    : (v) => setState(() => _dragging = v),
                onChangeEnd: (v) async {
                  await widget.player.seek(Duration(milliseconds: v.round()));
                  if (mounted) setState(() => _dragging = null);
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(formatDuration(Duration(milliseconds: value.round()))),
                  Text(formatDuration(duration)),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
