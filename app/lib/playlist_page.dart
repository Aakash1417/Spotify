import 'package:audio_service/audio_service.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'desktop.dart';
import 'edit_song_page.dart';
import 'library_store.dart';
import 'player_widgets.dart';

/// Asks for confirmation, then deletes [song] locally and on the server.
Future<void> confirmDeleteSong(
  BuildContext context,
  LibraryStore store,
  Song song,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Delete song?'),
      content: Text(
        'Delete "${song.title}" from your server and this device? This can\'t be undone. '
        'You need to be online.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (confirmed != true) return;
  String message;
  try {
    await store.deleteSong(song);
    message = 'Deleted ${song.title}';
  } on ApiException catch (e) {
    message = e.message;
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Lets the user pick an image from their gallery and sets it as the playlist's cover.
Future<void> pickAndUploadPlaylistCover(
  BuildContext context,
  LibraryStore store,
  Playlist playlist,
) async {
  String message;
  try {
    final picked = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 1000,
      maxHeight: 1000,
      imageQuality: 88,
    );
    if (picked == null) return;
    final bytes = await prepareCover(await picked.readAsBytes());
    await store.api.uploadPlaylistCover(playlist.id, bytes);
    await store.refresh();
    return;
  } on ApiException catch (e) {
    message = e.message;
  } on Exception {
    message = 'Could not open that picture';
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Prompts for a playlist name and returns it, or null if cancelled.
Future<String?> showPlaylistNameDialog(
  BuildContext context, {
  required String title,
  String initialName = '',
  String confirmLabel = 'Save',
}) async {
  final controller = TextEditingController(text: initialName);
  final result = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(
          hintText: 'Playlist name',
          border: OutlineInputBorder(),
        ),
        onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(controller.text.trim()),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  controller.dispose();
  return (result == null || result.isEmpty) ? null : result;
}

/// Lets the user pick an existing playlist or create a new one.
/// Returns the chosen [Playlist], or null if cancelled.
Future<Playlist?> showPlaylistPicker(
  BuildContext context,
  Api api, {
  required String title,
  int? excludeId,
}) async {
  List<Playlist> playlists;
  try {
    playlists = (await api.playlists())
        .where((p) => p.id != excludeId)
        .toList();
  } on ApiException catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(e.message)));
    }
    return null;
  }
  if (!context.mounted) return null;

  return showModalBottomSheet<Playlist>(
    context: context,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            title: Text(
              title,
              style: Theme.of(sheetContext).textTheme.titleMedium,
            ),
            trailing: TextButton.icon(
              icon: const Icon(Icons.add),
              label: const Text('New'),
              onPressed: () async {
                final name = await showPlaylistNameDialog(
                  sheetContext,
                  title: 'New playlist',
                  confirmLabel: 'Create',
                );
                if (name == null) return;
                try {
                  final created = await api.createPlaylist(name);
                  if (sheetContext.mounted) {
                    Navigator.of(sheetContext).pop(created);
                  }
                } on ApiException catch (e) {
                  if (!sheetContext.mounted) return;
                  // Closed so the message isn't hidden behind the sheet.
                  Navigator.of(sheetContext).pop();
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(SnackBar(content: Text(e.message)));
                }
              },
            ),
          ),
          const Divider(height: 1),
          if (playlists.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text('No other playlists yet. Tap New to create one.'),
            )
          else
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: playlists.length,
                itemBuilder: (context, i) {
                  final p = playlists[i];
                  return ListTile(
                    leading: const Icon(Icons.queue_music),
                    title: Text(p.name),
                    subtitle: Text(
                      '${p.songCount} ${p.songCount == 1 ? 'song' : 'songs'}',
                    ),
                    onTap: () => Navigator.of(sheetContext).pop(p),
                  );
                },
              ),
            ),
        ],
      ),
    ),
  );
}

class PlaylistPage extends StatefulWidget {
  const PlaylistPage({
    super.key,
    required this.store,
    required this.playlist,
    required this.player,
    required this.onPlay,
  });

  final LibraryStore store;
  final Playlist playlist;
  final AudioPlayer player;
  final Future<void> Function(List<Song> songs, int index) onPlay;

  @override
  State<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage> {
  bool _reordering = false;
  List<Song> _draft = const [];

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _move(Song song) async {
    final target = await showPlaylistPicker(
      context,
      widget.store.api,
      title: 'Move to playlist',
      excludeId: widget.playlist.id,
    );
    if (target == null) return;
    try {
      await widget.store.api.moveSong(widget.playlist.id, song.id, target.id);
      _snack('Moved to ${target.name}');
      await widget.store.refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _addToAnother(Song song) async {
    final target = await showPlaylistPicker(
      context,
      widget.store.api,
      title: 'Add to playlist',
      excludeId: widget.playlist.id,
    );
    if (target == null) return;
    try {
      await widget.store.api.addSongToPlaylist(target.id, song.id);
      _snack('Added to ${target.name}');
      await widget.store.refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _remove(Song song) async {
    try {
      await widget.store.api.removeSongFromPlaylist(
        widget.playlist.id,
        song.id,
      );
      _snack('Removed from ${widget.playlist.name}');
      await widget.store.refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _saveOrder() async {
    final ids = [for (final s in _draft) s.id];
    setState(() => _reordering = false);
    try {
      await widget.store.api.reorderPlaylist(widget.playlist.id, ids);
      await widget.store.refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _resetCover(Playlist playlist) async {
    try {
      await widget.store.api.deletePlaylistCover(playlist.id);
      await widget.store.refresh();
    } on ApiException catch (e) {
      _snack(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final live =
            widget.store.library?.playlists
                .where((p) => p.id == widget.playlist.id)
                .firstOrNull ??
            widget.playlist;
        final songs = widget.store.library?.songsOf(live.id) ?? const [];
        return _buildPage(live, songs);
      },
    );
  }

  Widget _buildPage(Playlist playlist, List<Song> songs) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_reordering ? 'Reorder playlist' : playlist.name),
        actions: [
          if (_reordering) ...[
            IconButton(
              tooltip: 'Cancel',
              icon: const Icon(Icons.close),
              onPressed: () => setState(() => _reordering = false),
            ),
            TextButton(onPressed: _saveOrder, child: const Text('Done')),
          ] else
            PopupMenuButton<String>(
              onSelected: (action) {
                if (action == 'reorder') {
                  setState(() {
                    _draft = List.of(songs);
                    _reordering = true;
                  });
                } else if (action == 'cover') {
                  pickAndUploadPlaylistCover(context, widget.store, playlist);
                } else if (action == 'reset_cover') {
                  _resetCover(playlist);
                }
              },
              itemBuilder: (_) => [
                if (songs.length > 1)
                  const PopupMenuItem(value: 'reorder', child: Text('Reorder')),
                const PopupMenuItem(
                  value: 'cover',
                  child: Text('Change cover'),
                ),
                if (playlist.coverVersion > 0)
                  const PopupMenuItem(
                    value: 'reset_cover',
                    child: Text('Use song covers'),
                  ),
              ],
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: GestureDetector(
              onTap: () =>
                  pickAndUploadPlaylistCover(context, widget.store, playlist),
              child: SizedBox.square(
                dimension: 160,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    PlaylistCover(
                      store: widget.store,
                      playlist: playlist,
                      radius: 12,
                    ),
                    Positioned(
                      right: 6,
                      bottom: 6,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: const Padding(
                          padding: EdgeInsets.all(6),
                          child: Icon(
                            Icons.edit,
                            size: 16,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: _reordering
                ? ReorderableListView.builder(
                    // Desktop adds its own handle on top of ours otherwise.
                    buildDefaultDragHandles: !isWindows,
                    itemCount: _draft.length,
                    onReorderItem: (oldIndex, newIndex) {
                      setState(() {
                        final song = _draft.removeAt(oldIndex);
                        _draft.insert(newIndex, song);
                      });
                    },
                    itemBuilder: (context, i) {
                      final song = _draft[i];
                      return ListTile(
                        key: ValueKey(song.id),
                        leading: SizedBox(
                          width: 48,
                          height: 48,
                          child: CoverArt(store: widget.store, songId: song.id),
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
                        trailing: ReorderableDragStartListener(
                          index: i,
                          child: const Icon(Icons.drag_handle),
                        ),
                      );
                    },
                  )
                : songs.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(32),
                      child: Text(
                        'No songs in this playlist yet.',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : StreamBuilder<SequenceState?>(
                    stream: widget.player.sequenceStateStream,
                    builder: (context, snapshot) {
                      final current =
                          snapshot.data?.currentSource?.tag as MediaItem?;
                      return ListView.builder(
                        itemCount: songs.length,
                        itemBuilder: (context, i) {
                          final song = songs[i];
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
                            trailing: PopupMenuButton<String>(
                              onSelected: (action) {
                                switch (action) {
                                  case 'edit':
                                    Navigator.of(context).push(
                                      MaterialPageRoute<void>(
                                        builder: (_) => EditSongPage(
                                          store: widget.store,
                                          song: song,
                                          onPlay: widget.onPlay,
                                        ),
                                      ),
                                    );
                                  case 'move':
                                    _move(song);
                                  case 'add':
                                    _addToAnother(song);
                                  case 'remove':
                                    _remove(song);
                                  case 'delete':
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
                                  value: 'move',
                                  child: Text('Move to playlist…'),
                                ),
                                PopupMenuItem(
                                  value: 'add',
                                  child: Text('Add to another playlist…'),
                                ),
                                PopupMenuItem(
                                  value: 'remove',
                                  child: Text('Remove from playlist'),
                                ),
                                PopupMenuItem(
                                  value: 'delete',
                                  child: Text('Delete song'),
                                ),
                              ],
                            ),
                            onTap: () => widget.onPlay(songs, i),
                          );
                        },
                      );
                    },
                  ),
          ),
          MiniPlayer(player: widget.player, store: widget.store),
        ],
      ),
    );
  }
}
