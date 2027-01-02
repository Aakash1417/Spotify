import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'api.dart';

class SyncProgress {
  const SyncProgress({
    this.done = 0,
    this.total = 0,
    this.running = false,
    this.error,
  });

  final int done;
  final int total;
  final bool running;
  final String? error;
}

class SavedPlayback {
  const SavedPlayback({
    required this.songIds,
    required this.index,
    required this.position,
    required this.shuffle,
    required this.loopMode,
    this.from,
  });

  final List<int> songIds;
  final int index;
  final Duration position;
  final bool shuffle;
  final String loopMode;

  /// The name of the playlist the songs came from.
  final String? from;
}

/// The library as last seen on the server, plus the songs synced to this device.
/// All covers are kept here too, whether or not their songs are synced.
///
/// Synced files are named after the song's ID and version, so a file is only
/// used while it matches what the server has.
class LibraryStore extends ChangeNotifier {
  LibraryStore(this.api, Directory root)
    : _dir = Directory('${root.path}/library') {
    _open();
  }

  final Api api;
  final Directory _dir;
  final _files = <String>{};
  final _fetching = <String, Future<void>>{};
  bool _savingCovers = false;
  bool _disposed = false;

  Library? library;

  /// What to sync: the whole library, or only [syncPlaylists].
  bool syncEverything = false;
  Set<int> syncPlaylists = {};

  /// Song IDs deleted while offline, waiting to be deleted on the server.
  Set<int> pendingDeletes = {};

  /// Whether to level song volume to a shared loudness target.
  bool normalizeVolume = true;

  /// Null until the first sync since the app was opened.
  final progress = ValueNotifier<SyncProgress?>(null);

  bool get hasSyncChoice => syncEverything || syncPlaylists.isNotEmpty;

  File get _state => File('${_dir.path}/state.json');
  File get _playback => File('${_dir.path}/playback.json');
  File _file(String name) => File('${_dir.path}/files/$name');
  static String _audioName(Song s) => '${s.id}-${s.audioVersion}.audio';
  static String _coverName(Song s) => '${s.id}-${s.version}.cover';
  static String _playlistCoverName(Playlist p) =>
      'playlist-${p.id}-${p.coverVersion}.cover';

  void _open() {
    if (_state.existsSync()) {
      try {
        final json = jsonDecode(_state.readAsStringSync()) as Map;
        // Another server's IDs would point at the wrong songs.
        if (json['server'] == api.server) {
          syncEverything = json['everything'] as bool;
          syncPlaylists = (json['playlists'] as List).cast<int>().toSet();
          pendingDeletes = ((json['pending_deletes'] as List?) ?? const [])
              .cast<int>()
              .toSet();
          normalizeVolume = (json['normalize_volume'] as bool?) ?? true;
          library = Library.fromJson(json['library'] as Map<String, dynamic>);
        }
      } on Object {
        library = null; // Damaged, so start again.
      }
      if (library == null) {
        syncEverything = false;
        syncPlaylists = {};
        pendingDeletes = {};
        _dir.deleteSync(recursive: true);
      }
    }
    final files = Directory('${_dir.path}/files')..createSync(recursive: true);
    for (final file in files.listSync()) {
      final name = file.uri.pathSegments.last;
      if (name.endsWith('.part')) {
        file.deleteSync(); // Left behind when the app closed mid-download.
      } else {
        _files.add(name);
      }
    }
  }

  void _save() {
    final library = this.library;
    if (library == null) return;
    // Swapped in whole, so closing the app halfway can't damage it.
    File('${_state.path}.new')
      ..writeAsStringSync(
        jsonEncode({
          'server': api.server,
          'everything': syncEverything,
          'playlists': syncPlaylists.toList(),
          'pending_deletes': pendingDeletes.toList(),
          'normalize_volume': normalizeVolume,
          'library': library.json,
        }),
      )
      ..renameSync(_state.path);
  }

  void setNormalizeVolume(bool value) {
    if (normalizeVolume == value) return;
    normalizeVolume = value;
    _save();
    notifyListeners();
  }

  Song? song(int id) => library?.byId[id];

  SavedPlayback? loadPlayback() {
    if (!_playback.existsSync()) return null;
    try {
      final json = jsonDecode(_playback.readAsStringSync()) as Map;
      if (json['server'] != api.server) return null;
      return SavedPlayback(
        songIds: (json['song_ids'] as List).cast<int>(),
        index: json['index'] as int,
        position: Duration(milliseconds: json['position_ms'] as int),
        shuffle: json['shuffle'] as bool? ?? false,
        loopMode: json['loop_mode'] as String? ?? 'off',
        from: json['from'] as String?,
      );
    } on Object {
      return null;
    }
  }

  void savePlayback(SavedPlayback saved) {
    if (saved.songIds.isEmpty) return;
    try {
      File('${_playback.path}.new')
        ..writeAsStringSync(
          jsonEncode({
            'server': api.server,
            'song_ids': saved.songIds,
            'index': saved.index,
            'position_ms': saved.position.inMilliseconds,
            'shuffle': saved.shuffle,
            'loop_mode': saved.loopMode,
            'from': saved.from,
          }),
        )
        ..renameSync(_playback.path);
    } on FileSystemException {
      // Non-fatal if storage is temporarily unavailable.
    }
  }

  /// The synced audio of [song], or null if it has to be streamed.
  File? audio(Song song) =>
      _files.contains(_audioName(song)) ? _file(_audioName(song)) : null;

  /// The saved cover of [song]. The file is empty if the song has no cover.
  File? cover(Song song) =>
      _files.contains(_coverName(song)) ? _file(_coverName(song)) : null;

  /// Whether [song] is known to have no cover.
  bool lacksCover(Song song) => cover(song)?.lengthSync() == 0;

  /// The saved custom cover of [playlist].
  File? playlistCover(Playlist playlist) =>
      _files.contains(_playlistCoverName(playlist))
      ? _file(_playlistCoverName(playlist))
      : null;

  Map<String, Uri> _covers(Library library) => {
    for (final p in library.playlists)
      if (p.coverVersion > 0) _playlistCoverName(p): api.playlistCoverUri(p),
    for (final s in library.songs) _coverName(s): api.coverUri(s),
  };

  /// Saves the covers that aren't on this device yet, and deletes old ones.
  /// Does not contact the server if there are none to fetch.
  Future<void> saveCovers() async {
    if (_savingCovers) return;
    _savingCovers = true;
    try {
      while (!_disposed && library != null) {
        // Looked up again each time, as the library may have been refreshed.
        final covers = _covers(library!);
        final missing = covers.keys.where((n) => !_files.contains(n));
        if (missing.isEmpty) {
          await _remove(
            _files.where((n) => n.endsWith('.cover') && !covers.containsKey(n)),
          );
          return;
        }
        await _fetchCover(covers[missing.first]!, missing.first);
      }
    } on ApiException {
      // Offline, for example. Tried again after the next refresh or launch.
    } on FileSystemException {
      // The device is full. Covers still load from the server.
    } finally {
      _savingCovers = false;
    }
  }

  /// Deletes [song] on the server, then here. This needs the internet, so
  /// nothing changes on this device if the server can't be reached.
  Future<void> deleteSong(Song song) async {
    try {
      await api.deleteSong(song.id);
    } on ApiException catch (e) {
      if (!e.notFound) rethrow; // Already gone from the server.
    }
    final current = library;
    if (current != null) {
      final songs = (current.json['songs'] as List)
          .where((s) => (s as Map)['id'] != song.id)
          .toList();
      final playlists = [
        for (final p in current.json['playlists'] as List)
          () {
            final map = Map<String, dynamic>.from(p as Map);
            final ids = ((map['song_ids'] as List?) ?? const [])
                .cast<int>()
                .where((id) => id != song.id)
                .toList();
            map['song_ids'] = ids;
            map['song_count'] = ids.length;
            return map;
          }(),
      ];
      library = Library.fromJson({'songs': songs, 'playlists': playlists});
    }
    await _remove([
      if (_files.contains(_audioName(song))) _audioName(song),
      if (_files.contains(_coverName(song))) _coverName(song),
    ]);
    _save();
    if (!_disposed) notifyListeners();
  }

  /// Sends song deletions queued by older versions of the app, which deleted
  /// songs offline. Newer versions only delete while online.
  Future<void> flushPendingDeletes() async {
    for (final id in pendingDeletes.toList()) {
      if (_disposed) return;
      try {
        await api.deleteSong(id);
        pendingDeletes.remove(id);
        _save();
      } on ApiException catch (e) {
        if (e.notFound) {
          pendingDeletes.remove(id);
          _save();
        } else {
          return; // Still offline or server unreachable; retry later.
        }
      }
    }
  }

  Future<void> refresh({bool scan = false}) async {
    await flushPendingDeletes();
    if (scan) await api.scan();
    final latest = await api.library();
    if (_disposed) return;
    library = latest;
    _save();
    notifyListeners();
  }

  void chooseSync({required bool everything, required Set<int> playlists}) {
    syncEverything = everything;
    syncPlaylists = playlists;
    _save();
    notifyListeners();
  }

  List<Song> _wanted(Library library) {
    if (syncEverything) return library.songs;
    final ids = {
      for (final p in library.playlists)
        if (syncPlaylists.contains(p.id)) ...p.songIds,
    };
    return library.songs.where((s) => ids.contains(s.id)).toList();
  }

  /// Makes the files on this device match the chosen songs on the server.
  Future<void> sync() async {
    if (progress.value?.running ?? false) return;
    var done = 0, total = 0, missing = 0;
    void report({bool running = false, String? error}) {
      if (_disposed) return;
      progress.value = SyncProgress(
        done: done,
        total: total,
        running: running,
        error: error,
      );
    }

    report(running: true);
    try {
      await refresh();
      if (_disposed) return;
      final wanted = _wanted(library!);
      total = wanted.length;
      final keep = {
        ..._covers(library!).keys,
        for (final s in wanted) _audioName(s),
      };
      await _remove(_files.where((n) => !keep.contains(n)));
      for (final song in wanted) {
        if (_disposed) return;
        report(running: true);
        try {
          await _fetch(api.streamUri(song), _audioName(song));
          await _fetchCover(api.coverUri(song), _coverName(song));
          done++;
        } on ApiException catch (e) {
          if (!e.notFound) rethrow;
          missing++; // Deleted from the server during the sync.
        }
      }
      report(error: missing == 0 ? null : '$missing could not be downloaded');
    } on ApiException catch (e) {
      report(error: e.message);
    } on FileSystemException {
      report(error: 'Could not save. Is the device full?');
    }
    if (!_disposed) notifyListeners();
  }

  /// Saves an empty file if there is no cover, so it isn't asked for again.
  Future<void> _fetchCover(Uri uri, String name) async {
    try {
      await _fetch(uri, name);
    } on ApiException catch (e) {
      if (!e.notFound) rethrow;
      await _file(name).writeAsBytes(const []);
      _files.add(name);
      if (!_disposed) notifyListeners();
    }
  }

  /// Syncing and saving covers can want the same file, so it is shared.
  Future<void> _fetch(Uri uri, String name) async {
    if (_files.contains(name)) return;
    await (_fetching[name] ??= _download(
      uri,
      name,
    ).whenComplete(() => unawaited(_fetching.remove(name))));
  }

  Future<void> _download(Uri uri, String name) async {
    final part = _file('$name.part');
    await api.download(uri, part);
    await part.rename(_file(name).path);
    _files.add(name);
    if (!_disposed) notifyListeners();
  }

  Future<void> _remove(Iterable<String> names) async {
    for (final name in names.toList()) {
      try {
        await _file(name).delete();
        _files.remove(name);
      } on FileSystemException {
        // In use (on Windows). The next sync tries again.
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    progress.dispose();
    super.dispose();
  }
}
