/// The Windows screen: the library on the left, what's in the selected list in
/// the middle, and the player along the bottom. Android has its own screens.
library;

import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart' show DragToMoveArea;

import 'add_songs_page.dart';
import 'api.dart';
import 'desktop.dart';
import 'downloader.dart';
import 'edit_song_page.dart';
import 'library_store.dart';
import 'player_route.dart';
import 'player_widgets.dart';
import 'playlist_page.dart';
import 'sync_tile.dart';
import 'window_chrome.dart';

const _panel = Color(0xFF121212);
const _raised = Color(0xFF2A2A2A);
const _muted = Color(0xFFB3B3B3);

typedef PlaySongs = Future<void> Function(
  List<Song> songs,
  int index, {
  String from,
});

enum _View { list, search, settings }

class DesktopHome extends StatefulWidget {
  const DesktopHome({
    super.key,
    required this.store,
    required this.player,
    required this.downloader,
    required this.error,
    required this.onPlay,
    required this.onRefresh,
    required this.onCreatePlaylist,
    required this.onRenamePlaylist,
    required this.onDeletePlaylist,
    required this.onLogout,
  });

  final LibraryStore store;
  final AudioPlayer player;
  final Downloader downloader;

  /// Why the library couldn't be loaded the first time.
  final String? error;
  final PlaySongs onPlay;
  final Future<void> Function({bool scan}) onRefresh;
  final Future<void> Function() onCreatePlaylist;
  final Future<void> Function(Playlist playlist) onRenamePlaylist;
  final Future<void> Function(Playlist playlist) onDeletePlaylist;
  final Future<void> Function() onLogout;

  @override
  State<DesktopHome> createState() => _DesktopHomeState();
}

class _DesktopHomeState extends State<DesktopHome> {
  _View _view = _View.list;

  /// The open playlist, or null for all songs.
  int? _playlistId;

  void _open(int? playlistId) => setState(() {
    _view = _View.list;
    _playlistId = playlistId;
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        colorScheme: theme.colorScheme.copyWith(surface: _panel),
      ),
      // The top bar sits level with the window buttons, not below them.
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Column(
            children: [
              _topBar(),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: 260, child: _Panel(child: _sidebar())),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _Panel(
                          // Keeps search results while looking at something else.
                          child: IndexedStack(
                            index: _view.index,
                            sizing: StackFit.expand,
                            children: [_list(), _search(), _settings()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              _PlayerBar(player: widget.player, store: widget.store),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topBar() {
    Color? selected(_View view) =>
        _view == view ? Theme.of(context).colorScheme.primary : null;
    return SizedBox(
      width: double.infinity,
      height: windowBarHeight,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Behind everything else, so the empty space moves the window.
          const Positioned.fill(
            child: DragToMoveArea(child: SizedBox.expand()),
          ),
          const Positioned(
            left: 16,
            child: IgnorePointer(
              child: Text(
                'Vibify',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
              ),
            ),
          ),
          SizedBox(
            width: 400,
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                backgroundColor: _raised,
                foregroundColor: selected(_View.search) ?? Colors.white,
              ),
              icon: const Icon(Icons.search),
              label: const Text('Search & add songs'),
              onPressed: () => setState(() => _view = _View.search),
            ),
          ),
          Positioned(
            right: windowButtonsWidth + 8,
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Refresh',
                  icon: const Icon(Icons.refresh),
                  onPressed: () => widget.onRefresh(scan: true),
                ),
                IconButton(
                  tooltip: 'Settings',
                  color: selected(_View.settings),
                  icon: const Icon(Icons.settings),
                  onPressed: () => setState(() => _view = _View.settings),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sidebar() {
    final library = widget.store.library;
    final songs = library?.songs ?? const <Song>[];
    final playlists = library?.playlists ?? const <Playlist>[];
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Your Library',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: 'New playlist',
                icon: const Icon(Icons.add),
                onPressed: widget.onCreatePlaylist,
              ),
            ],
          ),
        ),
        Expanded(
          child: StreamBuilder<SequenceState?>(
            stream: widget.player.sequenceStateStream,
            builder: (context, snapshot) {
              final from =
                  (snapshot.data?.currentSource?.tag as MediaItem?)
                          ?.extras?['from']
                      as String?;
              return ListView(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                children: [
                  _entry(
                    cover: const ColoredBox(
                      color: _raised,
                      child: Icon(Icons.library_music),
                    ),
                    name: 'All songs',
                    count: songs.length,
                    selected: _playlistId == null,
                    playing: from == 'All songs',
                    onTap: () => _open(null),
                  ),
                  for (final p in playlists)
                    GestureDetector(
                      onSecondaryTapUp: (details) =>
                          _playlistMenu(p, details.globalPosition),
                      child: _entry(
                        cover: PlaylistCover(
                          store: widget.store,
                          playlist: p,
                          radius: 0,
                        ),
                        name: p.name,
                        count: p.songCount,
                        selected: _playlistId == p.id,
                        playing: from == p.name,
                        onTap: () => _open(p.id),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _entry({
    required Widget cover,
    required String name,
    required int count,
    required bool selected,
    required bool playing,
    required VoidCallback onTap,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    return Material(
      color: selected && _view == _View.list ? _raised : Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox.square(dimension: 48, child: cover),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: playing ? primary : Colors.white),
                    ),
                    Text(
                      '$count ${count == 1 ? 'song' : 'songs'}',
                      style: const TextStyle(color: _muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              if (playing)
                StreamBuilder<bool>(
                  stream: widget.player.playingStream,
                  initialData: widget.player.playing,
                  builder: (_, snap) =>
                      PlayingBars(playing: snap.data ?? false),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _playlistMenu(Playlist playlist, Offset at) async {
    final action = await _menuAt(context, at, const {
      'cover': 'Change cover',
      'rename': 'Rename',
      'delete': 'Delete',
    });
    if (!mounted || action == null) return;
    await _playlistAction(playlist, action);
  }

  Future<void> _playlistAction(Playlist playlist, String action) async {
    switch (action) {
      case 'cover':
        await pickAndUploadPlaylistCover(context, widget.store, playlist);
      case 'reset_cover':
        try {
          await widget.store.api.deletePlaylistCover(playlist.id);
          await widget.store.refresh();
        } on ApiException catch (e) {
          if (mounted) _snack(context, e.message);
        }
      case 'rename':
        await widget.onRenamePlaylist(playlist);
      case 'delete':
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Delete playlist?'),
            content: Text(
              'Delete "${playlist.name}"? Its songs stay in your library.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialog).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialog).pop(true),
                child: const Text('Delete'),
              ),
            ],
          ),
        );
        if (confirmed ?? false) await widget.onDeletePlaylist(playlist);
    }
  }

  Widget _list() {
    final library = widget.store.library;
    if (library == null) {
      return Center(
        child: widget.error == null
            ? const CircularProgressIndicator()
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(widget.error!),
                  TextButton(
                    onPressed: widget.onRefresh,
                    child: const Text('Try again'),
                  ),
                ],
              ),
      );
    }
    // Falls back to all songs if the open playlist has been deleted.
    final playlist = library.playlists
        .where((p) => p.id == _playlistId)
        .firstOrNull;
    return _SongList(
      key: ValueKey(playlist?.id),
      store: widget.store,
      player: widget.player,
      playlist: playlist,
      songs: playlist == null ? library.songs : library.songsOf(playlist.id),
      onPlay: widget.onPlay,
      onPlaylistAction: _playlistAction,
    );
  }

  Widget _search() => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 800),
      child: Padding(
        padding: const EdgeInsets.only(top: 12),
        child: AddSongsView(
          api: widget.store.api,
          downloader: widget.downloader,
        ),
      ),
    ),
  );

  Widget _settings() => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('Settings', style: Theme.of(context).textTheme.headlineMedium),
          const SizedBox(height: 16),
          ListTile(
            leading: const Icon(Icons.dns),
            title: const Text('Server'),
            subtitle: Text(widget.store.api.server),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.equalizer),
            title: const Text('Even out volume'),
            subtitle: const Text('Play songs at a similar volume'),
            value: widget.store.normalizeVolume,
            onChanged: widget.store.setNormalizeVolume,
          ),
          SyncTile(store: widget.store),
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            icon: const Icon(Icons.logout),
            label: const Text('Log out'),
            onPressed: widget.onLogout,
          ),
        ],
      ),
    ),
  );
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: _panel,
    borderRadius: BorderRadius.circular(8),
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}

void _snack(BuildContext context, String message) =>
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));

Future<String?> _menuAt(
  BuildContext context,
  Offset at,
  Map<String, String> items,
) {
  final size = MediaQuery.sizeOf(context);
  return showMenu<String>(
    context: context,
    position: RelativeRect.fromLTRB(
      at.dx,
      at.dy,
      size.width - at.dx,
      size.height - at.dy,
    ),
    items: [
      for (final e in items.entries)
        PopupMenuItem(value: e.key, child: Text(e.value)),
    ],
  );
}

Future<void> _toggleShuffle(AudioPlayer player) async {
  final enable = !player.shuffleModeEnabled;
  if (enable) await player.shuffle();
  await player.setShuffleModeEnabled(enable);
}

/// A playlist, or all songs: a large heading, then a table.
class _SongList extends StatefulWidget {
  const _SongList({
    super.key,
    required this.store,
    required this.player,
    required this.playlist,
    required this.songs,
    required this.onPlay,
    required this.onPlaylistAction,
  });

  final LibraryStore store;
  final AudioPlayer player;

  /// Null for all songs.
  final Playlist? playlist;
  final List<Song> songs;
  final PlaySongs onPlay;
  final Future<void> Function(Playlist playlist, String action)
  onPlaylistAction;

  @override
  State<_SongList> createState() => _SongListState();
}

class _SongListState extends State<_SongList> {
  final _filter = TextEditingController();

  /// The order just dragged into, until the server's answer arrives.
  List<Song>? _dragged;

  Future<Color>? _tint;
  String? _tintFor;

  @override
  void dispose() {
    _filter.dispose();
    super.dispose();
  }

  String get _name => widget.playlist?.name ?? 'All songs';

  Future<void> _reorder(List<Song> shown, int from, int to) async {
    final songs = List.of(shown);
    songs.insert(to, songs.removeAt(from));
    setState(() => _dragged = songs);
    try {
      await widget.store.api.reorderPlaylist(widget.playlist!.id, [
        for (final s in songs) s.id,
      ]);
      await widget.store.refresh();
    } on ApiException catch (e) {
      if (mounted) _snack(context, e.message);
    }
    if (mounted) setState(() => _dragged = null);
  }

  Future<void> _songAction(Song song, String action) async {
    final store = widget.store;
    final playlist = widget.playlist;
    switch (action) {
      case 'edit':
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => draggablePage(
              EditSongPage(store: store, song: song, onPlay: widget.onPlay),
            ),
          ),
        );
      case 'delete':
        await confirmDeleteSong(context, store, song);
      case 'add' || 'move':
        final target = await showPlaylistPicker(
          context,
          store.api,
          title: action == 'move' ? 'Move to playlist' : 'Add to playlist',
          excludeId: playlist?.id,
        );
        if (target == null) return;
        await _change(
          () => action == 'move'
              ? store.api.moveSong(playlist!.id, song.id, target.id)
              : store.api.addSongToPlaylist(target.id, song.id),
          '${action == 'move' ? 'Moved' : 'Added'} to ${target.name}',
        );
      case 'remove':
        await _change(
          () => store.api.removeSongFromPlaylist(playlist.id, song.id),
          'Removed from ${playlist!.name}',
        );
    }
  }

  Future<void> _change(Future<void> Function() change, String done) async {
    try {
      await change();
      if (mounted) _snack(context, done);
      await widget.store.refresh();
    } on ApiException catch (e) {
      if (mounted) _snack(context, e.message);
    }
  }

  Map<String, String> get _songMenu => {
    'edit': 'Edit',
    'add': 'Add to playlist…',
    if (widget.playlist != null) ...{
      'move': 'Move to playlist…',
      'remove': 'Remove from playlist',
    },
    'delete': 'Delete song',
  };

  @override
  Widget build(BuildContext context) {
    final all = _dragged ?? widget.songs;
    final songs = all.where((s) => s.matches(_filter.text)).toList();
    final canDrag = widget.playlist != null && _filter.text.trim().isEmpty;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = _Columns(
          album: constraints.maxWidth > 560,
          added: constraints.maxWidth > 760,
        );
        return StreamBuilder<SequenceState?>(
          stream: widget.player.sequenceStateStream,
          builder: (context, snapshot) {
            final item = snapshot.data?.currentSource?.tag as MediaItem?;
            Widget row(int i) => _SongRow(
              key: ValueKey(songs[i].id),
              store: widget.store,
              song: songs[i],
              index: i,
              columns: columns,
              current: item?.id == '${songs[i].id}',
              dragHandle: canDrag,
              menu: _songMenu,
              onPlay: () => widget.onPlay(songs, i, from: _name),
              onAction: (action) => _songAction(songs[i], action),
            );
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: _heading(context, all)),
                SliverToBoxAdapter(child: _actions(songs, item)),
                SliverToBoxAdapter(child: _titles(columns)),
                if (songs.isEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        all.isNotEmpty
                            ? 'No matching songs'
                            : widget.playlist == null
                            ? 'No songs yet. Use Search to add some.'
                            : 'No songs in this playlist yet.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: _muted),
                      ),
                    ),
                  )
                else if (canDrag)
                  SliverReorderableList(
                    itemCount: songs.length,
                    itemBuilder: (_, i) => row(i),
                    onReorderItem: (from, to) => _reorder(songs, from, to),
                  )
                else
                  SliverList.builder(
                    itemCount: songs.length,
                    itemBuilder: (_, i) => row(i),
                  ),
                const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
              ],
            );
          },
        );
      },
    );
  }

  /// The most common colour of the cover, as the background of the heading.
  Future<Color>? _tintColor(List<Song> songs) {
    final store = widget.store;
    final playlist = widget.playlist;
    final custom = playlist == null ? null : store.playlistCover(playlist);
    // The same pictures PlaylistCover shows: its own, four songs', or one.
    var covers = [
      ?custom,
      if (custom == null)
        for (final song in songs.where((s) => !store.lacksCover(s)).take(4))
          ?store.cover(song),
    ];
    if (playlist == null || covers.length < 4) {
      covers = covers.take(1).toList();
    }
    final paths = [for (final file in covers) file.path];
    if (paths.join('\n') != _tintFor) {
      _tintFor = paths.join('\n');
      _tint = paths.isEmpty
          ? null
          : mostCommonColor(paths).then((argb) {
              var color = argb == null ? _raised : Color(argb);
              // Pale covers are darkened so the white title stays readable.
              while (color.computeLuminance() > 0.18) {
                color = Color.lerp(color, Colors.black, 0.1)!;
              }
              return color;
            });
    }
    return _tint;
  }

  Widget _heading(BuildContext context, List<Song> songs) {
    final playlist = widget.playlist;
    final total = songs.fold(Duration.zero, (sum, s) => sum + s.length);
    final length = total.inHours > 0
        ? '${total.inHours} hr ${total.inMinutes % 60} min'
        : '${total.inMinutes} min';
    return FutureBuilder<Color>(
      future: _tintColor(songs),
      builder: (context, tint) => Container(
        padding: const EdgeInsets.fromLTRB(24, 32, 24, 20),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              tint.data ?? const Color(0xFF404040),
              Color.lerp(tint.data ?? const Color(0xFF404040), _panel, 0.55)!,
            ],
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            SizedBox.square(
              dimension: 160,
              child: playlist == null
                  ? const Material(
                      color: _raised,
                      borderRadius: BorderRadius.all(Radius.circular(6)),
                      child: Icon(Icons.library_music, size: 64),
                    )
                  : InkWell(
                      onTap: () => widget.onPlaylistAction(playlist, 'cover'),
                      child: PlaylistCover(
                        store: widget.store,
                        playlist: playlist,
                      ),
                    ),
            ),
            const SizedBox(width: 24),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(playlist == null ? 'Library' : 'Playlist'),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _name,
                      maxLines: 1,
                      style: const TextStyle(
                        fontSize: 72,
                        fontWeight: FontWeight.w900,
                        letterSpacing: -2,
                      ),
                    ),
                  ),
                  Text(
                    '${songs.length} ${songs.length == 1 ? 'song' : 'songs'}, '
                    '$length',
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _actions(List<Song> songs, MediaItem? item) {
    final playlist = widget.playlist;
    final primary = Theme.of(context).colorScheme.primary;
    final here = item?.extras?['from'] == _name;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
      child: Row(
        children: [
          StreamBuilder<PlayerState>(
            stream: widget.player.playerStateStream,
            builder: (context, snapshot) {
              final playing =
                  here &&
                  widget.player.playing &&
                  widget.player.processingState != ProcessingState.completed;
              return IconButton.filled(
                tooltip: playing ? 'Pause $_name' : 'Play $_name',
                iconSize: 32,
                style: IconButton.styleFrom(
                  backgroundColor: primary,
                  foregroundColor: Colors.black,
                  fixedSize: const Size.square(56),
                ),
                icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                onPressed: songs.isEmpty
                    ? null
                    : () {
                        if (playing) {
                          widget.player.pause();
                        } else if (here &&
                            widget.player.processingState !=
                                ProcessingState.completed) {
                          widget.player.play();
                        } else {
                          widget.onPlay(
                            songs,
                            widget.player.shuffleModeEnabled
                                ? Random().nextInt(songs.length)
                                : 0,
                            from: _name,
                          );
                        }
                      },
              );
            },
          ),
          const SizedBox(width: 16),
          StreamBuilder<bool>(
            stream: widget.player.shuffleModeEnabledStream,
            builder: (context, snapshot) => IconButton(
              tooltip: 'Shuffle this list',
              iconSize: 32,
              color: (snapshot.data ?? false) ? primary : _muted,
              icon: const Icon(Icons.shuffle),
              onPressed: () => _toggleShuffle(widget.player),
            ),
          ),
          if (playlist != null)
            PopupMenuButton<String>(
              tooltip: 'Playlist options',
              icon: const Icon(Icons.more_horiz, size: 32, color: _muted),
              onSelected: (action) => widget.onPlaylistAction(playlist, action),
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'rename', child: Text('Rename')),
                const PopupMenuItem(
                  value: 'cover',
                  child: Text('Change cover'),
                ),
                if (playlist.coverVersion > 0)
                  const PopupMenuItem(
                    value: 'reset_cover',
                    child: Text('Use song covers'),
                  ),
                const PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
          const Spacer(),
          SizedBox(
            width: 220,
            child: TextField(
              controller: _filter,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                hintText: 'Filter songs',
                prefixIcon: Icon(Icons.search, size: 18),
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _titles(_Columns columns) => Container(
    margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    padding: const EdgeInsets.symmetric(vertical: 8),
    decoration: const BoxDecoration(
      border: Border(bottom: BorderSide(color: _raised)),
    ),
    child: DefaultTextStyle.merge(
      style: const TextStyle(color: _muted, fontSize: 13),
      child: columns.row(
        number: const Text('#'),
        title: const Text('Title'),
        album: const Text('Album'),
        added: const Text('Date added'),
        length: const Icon(Icons.schedule, size: 16, color: _muted),
        end: const SizedBox.shrink(),
      ),
    ),
  );
}

/// Which columns there is room for, so the titles and rows line up.
class _Columns {
  const _Columns({required this.album, required this.added});

  final bool album;
  final bool added;

  Widget row({
    required Widget number,
    required Widget title,
    required Widget album,
    required Widget added,
    required Widget length,
    required Widget end,
  }) => Row(
    children: [
      SizedBox(width: 40, child: Center(child: number)),
      const SizedBox(width: 8),
      Expanded(flex: 5, child: title),
      if (this.album) ...[
        const SizedBox(width: 12),
        Expanded(flex: 3, child: album),
      ],
      if (this.added) SizedBox(width: 110, child: added),
      SizedBox(
        width: 64,
        child: Align(alignment: Alignment.centerRight, child: length),
      ),
      SizedBox(width: 80, child: end),
    ],
  );
}

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

class _SongRow extends StatefulWidget {
  const _SongRow({
    super.key,
    required this.store,
    required this.song,
    required this.index,
    required this.columns,
    required this.current,
    required this.dragHandle,
    required this.menu,
    required this.onPlay,
    required this.onAction,
  });

  final LibraryStore store;
  final Song song;
  final int index;
  final _Columns columns;
  final bool current;
  final bool dragHandle;
  final Map<String, String> menu;
  final VoidCallback onPlay;
  final void Function(String action) onAction;

  @override
  State<_SongRow> createState() => _SongRowState();
}

class _SongRowState extends State<_SongRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final song = widget.song;
    final primary = Theme.of(context).colorScheme.primary;
    final added = song.addedAt;
    const small = TextStyle(color: _muted, fontSize: 13);
    Text line(String text, [TextStyle style = small]) =>
        Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapUp: (details) async {
          final action = await _menuAt(
            context,
            details.globalPosition,
            widget.menu,
          );
          if (action != null && mounted) widget.onAction(action);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            color: _hovered ? _raised : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
            child: InkWell(
              onTap: widget.onPlay,
              borderRadius: BorderRadius.circular(4),
              child: SizedBox(
                height: 56,
                child: widget.columns.row(
                  number: _hovered
                      ? const Icon(Icons.play_arrow, size: 20)
                      : Text(
                          '${widget.index + 1}',
                          style: TextStyle(
                            color: widget.current ? primary : _muted,
                          ),
                        ),
                  title: Row(
                    children: [
                      SizedBox.square(
                        dimension: 40,
                        child: CoverArt(store: widget.store, songId: song.id),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            line(
                              song.title,
                              TextStyle(
                                color: widget.current ? primary : Colors.white,
                              ),
                            ),
                            line(song.artist),
                          ],
                        ),
                      ),
                    ],
                  ),
                  album: line(song.album),
                  added: line(
                    added == null
                        ? ''
                        : '${_months[added.month - 1]} ${added.day}, '
                              '${added.year}',
                  ),
                  length: Text(formatDuration(song.length), style: small),
                  end: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (widget.dragHandle && _hovered)
                        ReorderableDragStartListener(
                          index: widget.index,
                          child: const MouseRegion(
                            cursor: SystemMouseCursors.grab,
                            child: Tooltip(
                              message: 'Drag to reorder',
                              child: Icon(Icons.drag_handle, size: 20),
                            ),
                          ),
                        )
                      else if (widget.store.audio(song) != null)
                        const Icon(
                          Icons.download_done,
                          size: 16,
                          color: _muted,
                          semanticLabel: 'On this device',
                        ),
                      PopupMenuButton<String>(
                        tooltip: 'Song options',
                        icon: const Icon(Icons.more_horiz, size: 20),
                        onSelected: widget.onAction,
                        itemBuilder: (_) => [
                          for (final e in widget.menu.entries)
                            PopupMenuItem(value: e.key, child: Text(e.value)),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The song on the left, controls and seek bar in the middle, volume on the
/// right.
class _PlayerBar extends StatelessWidget {
  const _PlayerBar({required this.player, required this.store});

  final AudioPlayer player;
  final LibraryStore store;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 96,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: StreamBuilder<SequenceState?>(
          stream: player.sequenceStateStream,
          builder: (context, snapshot) {
            final state = snapshot.data;
            final item = state?.currentSource?.tag as MediaItem?;
            return Row(
              children: [
                Expanded(flex: 3, child: _nowPlaying(context, item)),
                Expanded(flex: 4, child: _controls(context, state, item)),
                Expanded(
                  flex: 3,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: VolumeBar(player: player),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _nowPlaying(BuildContext context, MediaItem? item) {
    if (item == null) return const SizedBox.shrink();
    return Row(
      children: [
        Tooltip(
          message: 'Now playing',
          child: InkWell(
            onTap: () => Navigator.of(context).push(
              SwipeDownRoute(
                builder: (_) =>
                    draggablePage(PlayerPage(player: player, store: store)),
              ),
            ),
            child: SizedBox.square(
              dimension: 56,
              child: CoverArt(store: store, songId: int.parse(item.id)),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
              Text(
                item.artist ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: _muted, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _controls(
    BuildContext context,
    SequenceState? state,
    MediaItem? item,
  ) {
    final primary = Theme.of(context).colorScheme.primary;
    final none = item == null;
    final shuffle = state?.shuffleModeEnabled ?? false;
    final loop = state?.loopMode ?? LoopMode.off;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 12,
          children: [
            IconButton(
              tooltip: 'Shuffle',
              color: shuffle ? primary : _muted,
              icon: const Icon(Icons.shuffle, size: 24),
              onPressed: none ? null : () => _toggleShuffle(player),
            ),
            IconButton(
              tooltip: 'Previous',
              icon: const Icon(Icons.skip_previous, size: 30),
              onPressed: none ? null : player.seekToPrevious,
            ),
            PlayPauseButton(player: player, size: 26, filled: true),
            IconButton(
              tooltip: 'Next',
              icon: const Icon(Icons.skip_next, size: 30),
              onPressed: none ? null : player.seekToNext,
            ),
            IconButton(
              tooltip: switch (loop) {
                LoopMode.off => 'Repeat off',
                LoopMode.all => 'Repeat all',
                LoopMode.one => 'Repeat one',
              },
              color: loop == LoopMode.off ? _muted : primary,
              icon: Icon(
                loop == LoopMode.one ? Icons.repeat_one : Icons.repeat,
                size: 24,
              ),
              onPressed: none
                  ? null
                  : () => player.setLoopMode(switch (loop) {
                      LoopMode.off => LoopMode.all,
                      LoopMode.all => LoopMode.one,
                      LoopMode.one => LoopMode.off,
                    }),
            ),
          ],
        ),
        _Seek(player: player, fallback: item?.duration ?? Duration.zero),
      ],
    );
  }
}

/// A one-line seek bar with the times at either end.
class _Seek extends StatefulWidget {
  const _Seek({required this.player, required this.fallback});

  final AudioPlayer player;
  final Duration fallback;

  @override
  State<_Seek> createState() => _SeekState();
}

class _SeekState extends State<_Seek> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    const small = TextStyle(color: _muted, fontSize: 11);
    return StreamBuilder<Duration>(
      stream: widget.player.positionStream,
      builder: (context, snapshot) {
        final duration = widget.player.duration ?? widget.fallback;
        final max = duration.inMilliseconds.toDouble();
        final value =
            (_dragging ?? (snapshot.data?.inMilliseconds ?? 0).toDouble())
                .clamp(0.0, max);
        return Row(
          children: [
            Text(
              formatDuration(Duration(milliseconds: value.round())),
              style: small,
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 4,
                  thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 6,
                  ),
                  overlayShape: const RoundSliderOverlayShape(
                    overlayRadius: 12,
                  ),
                ),
                child: SizedBox(
                  height: 24,
                  child: Slider(
                    max: max,
                    value: value,
                    onChanged: max == 0
                        ? null
                        : (v) => setState(() => _dragging = v),
                    onChangeEnd: (v) async {
                      await widget.player.seek(
                        Duration(milliseconds: v.round()),
                      );
                      if (mounted) setState(() => _dragging = null);
                    },
                  ),
                ),
              ),
            ),
            Text(formatDuration(duration), style: small),
          ],
        );
      },
    );
  }
}
