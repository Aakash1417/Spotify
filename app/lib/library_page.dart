import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';

import 'add_songs_page.dart';
import 'api.dart';
import 'desktop.dart';
import 'desktop_home.dart';
import 'downloader.dart';
import 'edit_song_page.dart';
import 'library_store.dart';
import 'player_widgets.dart';
import 'playlist_page.dart';
import 'sync_tile.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.api,
    required this.dataDir,
    this.player,
    required this.onLogout,
  });

  final Api api;

  /// Where synced songs are kept.
  final Directory dataDir;
  final AudioPlayer? player;
  final Future<void> Function() onLogout;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> with WidgetsBindingObserver {
  // Sends the login header straight from the native player to the server.
  late final _player =
      widget.player ?? AudioPlayer(useProxyForRequestHeaders: false);
  late final _store = LibraryStore(widget.api, widget.dataDir);
  // Lives here so downloads continue after switching tabs.
  late final _downloader = Downloader(widget.api, onAdded: _loadAll);
  late final StreamSubscription<PlayerException> _errors;
  late final StreamSubscription<SequenceState?> _sequenceSub;
  late final StreamSubscription<PlayerState> _stateSub;
  late final StreamSubscription<Duration> _positionSub;
  late final StreamSubscription<bool> _shuffleSub;
  late final StreamSubscription<LoopMode> _loopSub;
  DateTime _lastSavedPos = DateTime.fromMillisecondsSinceEpoch(0);
  bool _restored = false;
  bool _refreshing = false;
  int _tab = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _errors = _player.errorStream.listen((_) {
      _showMessage('Could not play that song');
    });
    _sequenceSub = _player.sequenceStateStream.listen((_) {
      _savePlayback();
      _applyTrackVolume();
    });
    _stateSub = _player.playerStateStream.listen((s) {
      if (!s.playing) _savePlayback();
    });
    _positionSub = _player.positionStream.listen((_) {
      final now = DateTime.now();
      if (now.difference(_lastSavedPos).inSeconds >= 3) {
        _lastSavedPos = now;
        _savePlayback();
      }
    });
    _shuffleSub = _player.shuffleModeEnabledStream.listen(
      (_) => _savePlayback(),
    );
    _loopSub = _player.loopModeStream.listen((_) => _savePlayback());
    unawaited(_tryRestorePlayback());
    _store.addListener(_store.saveCovers);
    _store.addListener(_applyTrackVolume);
    unawaited(_store.saveCovers());
    // The saved copy shows at once, then picks up changes from other devices.
    if (_store.library == null) {
      _loadAll();
    } else {
      unawaited(_refreshQuietly());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back in the app, or its window clicked on again.
    if (state == AppLifecycleState.resumed) unawaited(_refreshQuietly());
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _savePlayback();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _savePlayback();
    _errors.cancel();
    _sequenceSub.cancel();
    _stateSub.cancel();
    _positionSub.cancel();
    _shuffleSub.cancel();
    _loopSub.cancel();
    if (widget.player == null) _player.dispose();
    _downloader.dispose();
    _store.dispose();
    super.dispose();
  }

  void _applyTrackVolume() {
    final item = _player.sequenceState.currentSource?.tag as MediaItem?;
    final id = item == null ? null : int.tryParse(item.id);
    final song = id == null ? null : _store.song(id);
    final gain = _store.normalizeVolume ? (song?.loudnessGain ?? 1.0) : 1.0;
    unawaited(setTrackGain(_player, gain));
  }

  void _savePlayback() {
    final seq = _player.sequenceState;
    if (seq.sequence.isEmpty) return;
    final ids = [
      for (final source in seq.sequence)
        if (source.tag is MediaItem) int.tryParse((source.tag as MediaItem).id),
    ].whereType<int>().toList();
    if (ids.isEmpty) return;
    _store.savePlayback(
      SavedPlayback(
        songIds: ids,
        index: seq.currentIndex ?? 0,
        position: _player.position,
        shuffle: _player.shuffleModeEnabled,
        loopMode: _player.loopMode.name,
        from:
            (seq.currentSource?.tag as MediaItem?)?.extras?['from'] as String?,
      ),
    );
  }

  Future<void> _tryRestorePlayback() async {
    if (_restored) return;
    final library = _store.library;
    if (library == null) return;
    _restored = true;
    if (_player.sequenceState.sequence.isNotEmpty) return;
    final saved = _store.loadPlayback();
    if (saved == null) return;
    final songs = [for (final id in saved.songIds) ?library.byId[id]];
    if (songs.isEmpty) return;
    final index = saved.index.clamp(0, songs.length - 1);
    final loopMode = switch (saved.loopMode) {
      'all' => LoopMode.all,
      'one' => LoopMode.one,
      _ => LoopMode.off,
    };
    try {
      await _player.setLoopMode(loopMode);
      await _player.setAudioSources(
        [for (final song in songs) _source(song, saved.from)],
        initialIndex: index,
        initialPosition: saved.position,
      );
      if (saved.shuffle) await _player.setShuffleModeEnabled(true);
    } on PlayerException {
      // Saved song could not be loaded; leave the player idle.
    } on PlayerInterruptedException {
      // User started playing something else first.
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _loadAll({bool scan = false}) async {
    try {
      await _store.refresh(scan: scan);
      unawaited(_tryRestorePlayback());
      if (mounted) setState(() => _error = null);
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.unauthorized) {
        await widget.onLogout();
      } else if (_store.library != null) {
        _showMessage(e.message); // Synced songs still play.
      } else {
        setState(() => _error = e.message);
      }
    }
  }

  /// A refresh nobody asked for, so being offline is not worth a message.
  Future<void> _refreshQuietly() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      await _store.refresh();
      unawaited(_tryRestorePlayback());
      if (mounted) setState(() => _error = null);
    } on ApiException catch (e) {
      if (e.unauthorized && mounted) await widget.onLogout();
    } on FileSystemException {
      // The list is up to date on screen; it is saved again next time.
    } finally {
      _refreshing = false;
    }
  }

  AudioSource _source(Song song, String? from) {
    final coverFile = _store.cover(song);
    final hasLocalCover = coverFile != null && coverFile.lengthSync() > 0;
    final tag = MediaItem(
      id: '${song.id}',
      title: song.title,
      artist: song.artist,
      album: song.album,
      duration: song.length,
      // Windows can't log in to fetch art for its media controls.
      artUri: hasLocalCover
          ? Uri.file(coverFile.path)
          : isWindows
          ? null
          : widget.api.coverUri(song),
      artHeaders: hasLocalCover ? null : widget.api.headers,
      extras: from == null ? null : {'from': from},
    );
    final file = _store.audio(song);
    final whole = file != null
        ? AudioSource.file(file.path, tag: tag)
        : AudioSource.uri(
            widget.api.streamUri(song),
            headers: widget.api.headers,
            tag: tag,
          );
    if (!song.isTrimmed) return whole;
    return ClippingAudioSource(
      child: whole,
      start: song.trimStart,
      end: song.trimEnd,
      tag: tag,
    );
  }

  /// Plays [songs] in order, starting at [index]. The player shows [from] as
  /// where they came from.
  Future<void> _play(
    List<Song> songs,
    int index, {
    String from = 'All songs',
  }) async {
    try {
      final loaded = _player.setAudioSources([
        for (final song in songs) _source(song, from),
      ], initialIndex: index);
      // On Windows, playing before the new song has loaded resumes a paused one
      // for a moment.
      if (!isWindows) unawaited(_player.play());
      await loaded;
      if (isWindows) unawaited(_player.play());
    } on PlayerInterruptedException {
      // Another song was tapped before this one loaded.
    } on PlayerException {
      // Reported through errorStream.
    }
  }

  Future<void> _createPlaylist() async {
    final name = await showPlaylistNameDialog(
      context,
      title: 'New playlist',
      confirmLabel: 'Create',
    );
    if (name == null) return;
    try {
      await widget.api.createPlaylist(name);
      await _loadAll();
    } on ApiException catch (e) {
      _showMessage(e.message);
    }
  }

  Future<void> _renamePlaylist(Playlist playlist) async {
    final name = await showPlaylistNameDialog(
      context,
      title: 'Rename playlist',
      initialName: playlist.name,
    );
    if (name == null) return;
    try {
      await widget.api.renamePlaylist(playlist.id, name);
      await _loadAll();
    } on ApiException catch (e) {
      _showMessage(e.message);
    }
  }

  Future<void> _deletePlaylist(Playlist playlist) async {
    try {
      await widget.api.deletePlaylist(playlist.id);
      _showMessage('Deleted ${playlist.name}');
      await _loadAll();
    } on ApiException catch (e) {
      _showMessage(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _store,
      builder: (context, _) => isWindows ? _buildDesktop() : _buildPage(),
    );
  }

  Widget _buildDesktop() => DesktopHome(
    store: _store,
    player: _player,
    downloader: _downloader,
    error: _error,
    onPlay: _play,
    onRefresh: _loadAll,
    onCreatePlaylist: _createPlaylist,
    onRenamePlaylist: _renamePlaylist,
    onDeletePlaylist: _deletePlaylist,
    onLogout: widget.onLogout,
  );

  Widget _buildPage() {
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (_tab) {
          0 => 'Home',
          1 => 'Search',
          _ => 'Settings',
        }),
        actions: [
          if (_tab == 0)
            IconButton(
              tooltip: 'New playlist',
              icon: const Icon(Icons.playlist_add),
              onPressed: _createPlaylist,
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: switch (_tab) {
              0 => _buildHomeTab(),
              1 => AddSongsView(api: widget.api, downloader: _downloader),
              _ => _buildSettingsTab(),
            },
          ),
          MiniPlayer(player: _player, store: _store),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) {
          setState(() => _tab = i);
          if (i == 0) _loadAll();
        },
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.search), label: 'Search'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'Settings'),
        ],
      ),
    );
  }

  Future<void> _showPlaylistOptions(Playlist playlist) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image),
              title: const Text('Change cover'),
              onTap: () => Navigator.of(sheetContext).pop('cover'),
            ),
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('Rename'),
              onTap: () => Navigator.of(sheetContext).pop('rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete'),
              onTap: () => Navigator.of(sheetContext).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'cover') {
      await pickAndUploadPlaylistCover(context, _store, playlist);
    } else if (action == 'rename') {
      await _renamePlaylist(playlist);
    } else if (action == 'delete') {
      await _deletePlaylist(playlist);
    }
  }

  Widget _playlistCard(Playlist playlist, {required bool active}) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PlaylistPage(
              store: _store,
              playlist: playlist,
              player: _player,
              onPlay: (songs, index) =>
                  _play(songs, index, from: playlist.name),
            ),
          ),
        ),
        onLongPress: () => _showPlaylistOptions(playlist),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 58,
              child: PlaylistCover(
                store: _store,
                playlist: playlist,
                radius: 0,
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  playlist.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
            if (active)
              Padding(
                padding: const EdgeInsets.only(right: 10),
                child: StreamBuilder<bool>(
                  stream: _player.playingStream,
                  initialData: _player.playing,
                  builder: (_, snap) =>
                      PlayingBars(playing: snap.data ?? false),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHomeTab() {
    final songs = _store.library?.songs;
    final playlists = _store.library?.playlists ?? const <Playlist>[];
    if (songs == null) {
      return _error == null
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, textAlign: TextAlign.center),
                  TextButton(
                    onPressed: () {
                      setState(() => _error = null);
                      _loadAll();
                    },
                    child: const Text('Try again'),
                  ),
                ],
              ),
            );
    }
    return RefreshIndicator(
      onRefresh: () => _loadAll(scan: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          ListTile(
            leading: const Icon(Icons.library_music),
            title: const Text('All songs'),
            subtitle: Text(
              '${songs.length} ${songs.length == 1 ? 'song' : 'songs'}',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => AllSongsPage(
                  store: _store,
                  player: _player,
                  onPlay: _play,
                  onChanged: _loadAll,
                ),
              ),
            ),
          ),
          const Divider(height: 1),
          if (playlists.isNotEmpty)
            StreamBuilder<SequenceState?>(
              stream: _player.sequenceStateStream,
              builder: (context, snapshot) {
                final playingFrom =
                    (snapshot.data?.currentSource?.tag as MediaItem?)
                            ?.extras?['from']
                        as String?;
                return GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  padding: const EdgeInsets.all(12),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    mainAxisExtent: 58,
                  ),
                  itemCount: playlists.length,
                  itemBuilder: (_, i) => _playlistCard(
                    playlists[i],
                    active: playingFrom == playlists[i].name,
                  ),
                );
              },
            )
          else
            Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                children: [
                  const Text('No playlists yet.', textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    icon: const Icon(Icons.add),
                    label: const Text('New playlist'),
                    onPressed: _createPlaylist,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSettingsTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ListTile(
          leading: const Icon(Icons.dns),
          title: const Text('Server'),
          subtitle: Text(widget.api.server),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.equalizer),
          title: const Text('Even out volume'),
          subtitle: const Text('Play songs at a similar volume'),
          value: _store.normalizeVolume,
          onChanged: _store.setNormalizeVolume,
        ),
        SyncTile(store: _store),
        const SizedBox(height: 16),
        FilledButton.tonalIcon(
          icon: const Icon(Icons.logout),
          label: const Text('Log out'),
          onPressed: widget.onLogout,
        ),
      ],
    );
  }
}

class AllSongsPage extends StatefulWidget {
  const AllSongsPage({
    super.key,
    required this.store,
    required this.player,
    required this.onPlay,
    required this.onChanged,
  });

  final LibraryStore store;
  final AudioPlayer player;
  final Future<void> Function(List<Song> songs, int index) onPlay;
  final Future<void> Function({bool scan}) onChanged;

  @override
  State<AllSongsPage> createState() => _AllSongsPageState();
}

class _AllSongsPageState extends State<AllSongsPage> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _edit(Song song) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          EditSongPage(store: widget.store, song: song, onPlay: widget.onPlay),
    ),
  );

  Future<void> _addToPlaylist(Song song) async {
    final target = await showPlaylistPicker(
      context,
      widget.store.api,
      title: 'Add to playlist',
    );
    if (target == null) return;
    try {
      await widget.store.api.addSongToPlaylist(target.id, song.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('Added to ${target.name}')));
      await widget.onChanged();
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) =>
          _buildPage(widget.store.library?.songs ?? const []),
    );
  }

  Widget _buildPage(List<Song> songs) {
    final filtered = songs.where((s) => s.matches(_search.text)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('All songs')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                hintText: 'Filter songs',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => widget.onChanged(scan: true),
              child: filtered.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.all(32),
                      children: [
                        Text(
                          songs.isEmpty
                              ? 'No songs yet. Use the Search tab to add some.'
                              : 'No matching songs',
                          textAlign: TextAlign.center,
                        ),
                      ],
                    )
                  : StreamBuilder<SequenceState?>(
                      stream: widget.player.sequenceStateStream,
                      builder: (context, snapshot) {
                        final current =
                            snapshot.data?.currentSource?.tag as MediaItem?;
                        return ListView.builder(
                          physics: const AlwaysScrollableScrollPhysics(),
                          itemCount: filtered.length,
                          itemBuilder: (context, i) {
                            final song = filtered[i];
                            return ListTile(
                              selected: current?.id == '${song.id}',
                              leading: SizedBox(
                                width: 48,
                                height: 48,
                                child: CoverArt(
                                  store: widget.store,
                                  songId: song.id,
                                ),
                              ),
                              title: Text(
                                song.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                song.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (widget.store.audio(song) != null)
                                    const Padding(
                                      padding: EdgeInsets.only(right: 6),
                                      child: Icon(
                                        Icons.download_done,
                                        size: 16,
                                        semanticLabel: 'On this device',
                                      ),
                                    ),
                                  Text(formatDuration(song.length)),
                                  PopupMenuButton<String>(
                                    onSelected: (action) {
                                      if (action == 'add') _addToPlaylist(song);
                                      if (action == 'edit') _edit(song);
                                      if (action == 'delete') {
                                        confirmDeleteSong(
                                          context,
                                          widget.store,
                                          song,
                                        );
                                      }
                                    },
                                    itemBuilder: (_) => const [
                                      PopupMenuItem(
                                        value: 'edit',
                                        child: Text('Edit'),
                                      ),
                                      PopupMenuItem(
                                        value: 'add',
                                        child: Text('Add to playlist…'),
                                      ),
                                      PopupMenuItem(
                                        value: 'delete',
                                        child: Text('Delete song'),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              onTap: () => widget.onPlay(filtered, i),
                            );
                          },
                        );
                      },
                    ),
            ),
          ),
          MiniPlayer(player: widget.player, store: widget.store),
        ],
      ),
    );
  }
}
