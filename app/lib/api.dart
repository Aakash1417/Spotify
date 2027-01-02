import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// A song found online that can be downloaded.
class FoundSong {
  const FoundSong({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.coverUrl,
  });

  factory FoundSong.fromJson(Map<String, dynamic> json) => FoundSong(
    id: json['id'] as String,
    title: json['title'] as String,
    artist: json['artist'] as String,
    album: json['album'] as String,
    duration: Duration(seconds: json['duration'] as int),
    coverUrl: json['cover'] as String?,
  );

  /// The YouTube video ID.
  final String id;
  final String title;
  final String artist;
  final String album;
  final Duration duration;

  /// Art from YouTube Music, or null if there is none.
  final String? coverUrl;
}

class SearchResults {
  const SearchResults(
    this.songs, {
    this.collection = false,
    this.bestMatch = false,
    this.missing = const [],
    this.partial = false,
  });

  final List<FoundSong> songs;

  /// Whether these are all the tracks of an album or playlist, rather than
  /// alternatives to choose from.
  final bool collection;

  /// Whether the first song is the one a Spotify link is for.
  final bool bestMatch;

  /// Titles in the album or playlist that could not be found.
  final List<String> missing;

  /// Whether only the first 100 songs of a playlist could be read.
  final bool partial;
}

class Playlist {
  const Playlist({
    required this.id,
    required this.name,
    required this.songCount,
    this.coverVersion = 0,
    this.songIds = const [],
  });

  factory Playlist.fromJson(Map<String, dynamic> json) => Playlist(
    id: json['id'] as int,
    name: json['name'] as String,
    songCount: json['song_count'] as int,
    coverVersion: (json['cover_version'] as int?) ?? 0,
    songIds: (json['song_ids'] as List?)?.cast<int>() ?? const [],
  );

  final int id;
  final String name;
  final int songCount;
  final int coverVersion;

  /// In playlist order. Only filled in by [Api.library].
  final List<int> songIds;
}

/// All songs and playlists on the server.
class Library {
  Library.fromJson(this.json)
    : songs = [
        for (final song in json['songs'] as List)
          Song.fromJson(song as Map<String, dynamic>),
      ],
      playlists = [
        for (final playlist in json['playlists'] as List)
          Playlist.fromJson(playlist as Map<String, dynamic>),
      ];

  /// What the server sent, for saving on the device.
  final Map<String, dynamic> json;
  final List<Song> songs;
  final List<Playlist> playlists;
  late final byId = {for (final song in songs) song.id: song};

  List<Song> songsOf(int playlistId) => [
    for (final playlist in playlists)
      if (playlist.id == playlistId)
        for (final id in playlist.songIds) ?byId[id],
  ];
}

class Song {
  const Song({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.size = 0,
    this.version = 1,
    this.audioVersion = 1,
    this.trimStart = Duration.zero,
    this.trimEnd,
    this.loudness,
    this.addedAt,
  });

  static const targetLoudness = -14.0;

  static Duration _seconds(num s) => Duration(milliseconds: (s * 1000).round());

  factory Song.fromJson(Map<String, dynamic> json) => Song(
    id: json['id'] as int,
    title: json['title'] as String,
    artist: json['artist'] as String,
    album: json['album'] as String,
    duration: _seconds(json['duration'] as num),
    size: json['size'] as int,
    version: json['version'] as int,
    audioVersion: json['audio_version'] as int,
    trimStart: _seconds(json['trim_start'] as num),
    trimEnd: switch (json['trim_end']) {
      final num end => _seconds(end),
      _ => null,
    },
    loudness: (json['loudness'] as num?)?.toDouble(),
    // The server stores UTC without saying so.
    addedAt: switch (json['added_at']) {
      final String time => DateTime.tryParse('${time}Z')?.toLocal(),
      _ => null,
    },
  );

  final int id;
  final String title;
  final String artist;
  final String album;

  /// The length of the whole file. See [length] for the part that is played.
  final Duration duration;

  /// In bytes.
  final int size;

  /// Changes with every edit.
  final int version;

  /// Changes only when the audio itself is replaced.
  final int audioVersion;
  final Duration trimStart;

  /// Null to play to the end.
  final Duration? trimEnd;

  /// Integrated loudness in LUFS, or null if not measured yet.
  final double? loudness;

  /// When the song was added to the library.
  final DateTime? addedAt;

  bool get isTrimmed => trimStart > Duration.zero || trimEnd != null;
  Duration get length => (trimEnd ?? duration) - trimStart;

  /// Volume multiplier (0..1) that brings this song down to [targetLoudness].
  /// Quiet or unmeasured songs stay at 1.0 so they never clip.
  double get loudnessGain {
    final lufs = loudness;
    if (lufs == null || lufs <= targetLoudness) return 1.0;
    return pow(10.0, (targetLoudness - lufs) / 20.0).toDouble().clamp(0.0, 1.0);
  }

  bool matches(String query) {
    final q = query.trim().toLowerCase();
    return '$title\n$artist\n$album'.toLowerCase().contains(q);
  }
}

class ApiException implements Exception {
  const ApiException(
    this.message, {
    this.unauthorized = false,
    this.notFound = false,
  });

  final String message;
  final bool unauthorized;
  final bool notFound;

  @override
  String toString() => message;
}

/// Turns what the user typed into a base URL, assuming https.
String normalizeServer(String input) {
  var server = input.trim().replaceAll(RegExp(r'/+$'), '');
  if (!server.contains('://')) server = 'https://$server';
  final uri = Uri.tryParse(server);
  if (uri == null ||
      uri.host.isEmpty ||
      !const ['http', 'https'].contains(uri.scheme)) {
    throw const ApiException('That server address is not valid');
  }
  // Android blocks plain http playback in release builds.
  if (uri.scheme == 'http' && kReleaseMode) {
    throw const ApiException('The server address must use https');
  }
  return server;
}

/// A logged-in connection to the server.
class Api {
  Api({required this.server, required this.token, http.Client? client})
    : _client = client ?? http.Client();

  final String server;
  final String token;
  final http.Client _client;

  Map<String, String> get headers => {'Authorization': 'Bearer $token'};

  /// Logs in, or creates the account first if [signUp] is set.
  static Future<Api> login(
    String server,
    String username,
    String password, {
    bool signUp = false,
    http.Client? client,
  }) async {
    final c = client ?? http.Client();
    final base = normalizeServer(server);
    final body = await _send(
      () => c.post(
        Uri.parse('$base/api/${signUp ? 'signup' : 'login'}'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'username': username, 'password': password}),
      ),
      unauthorizedMessage: 'Wrong username or password',
    );
    return Api(
      server: base,
      token: (body as Map<String, dynamic>)['token'] as String,
      client: c,
    );
  }

  Future<Library> library() async {
    final body = await _send(
      () => _client.get(Uri.parse('$server/api/library'), headers: headers),
      timeout: const Duration(seconds: 30),
    );
    return Library.fromJson(body as Map<String, dynamic>);
  }

  /// Saves the details and trim of [song]. The cover is saved separately.
  Future<void> editSong(Song song) => _send(
    () => _client.patch(
      Uri.parse('$server/api/songs/${song.id}'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({
        'title': song.title,
        'artist': song.artist,
        'album': song.album,
        'trim_start': song.trimStart.inMilliseconds / 1000,
        'trim_end': switch (song.trimEnd) {
          final end? => end.inMilliseconds / 1000,
          null => null,
        },
      }),
    ),
    timeout: const Duration(seconds: 30),
  );

  /// Deletes [songId] from the server.
  Future<void> deleteSong(int songId) => _send(
    () => _client.delete(
      Uri.parse('$server/api/songs/$songId'),
      headers: headers,
    ),
  );

  /// Downloads a file from the server to [target].
  Future<void> download(Uri uri, File target) async {
    const stalled = Duration(seconds: 30);
    try {
      final request = http.Request('GET', uri)..headers.addAll(headers);
      final response = await _client.send(request).timeout(stalled);
      if (response.statusCode != 200) {
        final code = response.statusCode;
        unawaited(response.stream.drain<void>().catchError((_) {}));
        throw ApiException(
          code == 401 ? 'Please log in again' : 'Server error ($code)',
          unauthorized: code == 401,
          notFound: code == 404,
        );
      }
      final sink = target.openWrite();
      try {
        await sink.addStream(response.stream.timeout(stalled));
      } finally {
        await sink.close();
      }
      final expected = response.contentLength;
      if (expected != null && await target.length() != expected) {
        throw const ApiException('The download was cut short');
      }
    } on ApiException {
      rethrow;
    } on FileSystemException {
      rethrow;
    } on Exception {
      throw const ApiException('Could not reach the server');
    }
  }

  /// Asks the server to look for songs added to or removed from its folder.
  Future<void> scan() => _send(
    () => _client.post(Uri.parse('$server/api/scan'), headers: headers),
    timeout: const Duration(minutes: 5),
  );

  /// Uploads the MP3 of [song] and returns its ID on the server. The server
  /// keeps each song ID only once.
  Future<int> upload(File mp3, FoundSong song) async {
    final length = await mp3.length();
    final body = await _send(() async {
      final request =
          http.StreamedRequest(
              'POST',
              Uri.parse('$server/api/songs').replace(
                queryParameters: {
                  'title': song.title,
                  'artist': song.artist,
                  'album': song.album,
                  'source_id': song.id,
                },
              ),
            )
            ..headers.addAll(headers)
            ..contentLength = length;
      mp3.openRead().listen(
        request.sink.add,
        onError: request.sink.addError,
        onDone: request.sink.close,
        cancelOnError: true,
      );
      return http.Response.fromStream(await _client.send(request));
    }, timeout: const Duration(minutes: 15));
    return (body as Map<String, dynamic>)['id'] as int;
  }

  Future<void> logout() => _send(
    () => _client.post(Uri.parse('$server/api/logout'), headers: headers),
  );

  Future<List<Playlist>> playlists() async {
    final body = await _send(
      () => _client.get(Uri.parse('$server/api/playlists'), headers: headers),
    );
    return [
      for (final json in body as List)
        Playlist.fromJson(json as Map<String, dynamic>),
    ];
  }

  Future<Playlist> createPlaylist(String name) async {
    final body = await _send(
      () => _client.post(
        Uri.parse('$server/api/playlists'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({'name': name}),
      ),
    );
    return Playlist.fromJson(body as Map<String, dynamic>);
  }

  Future<Playlist> renamePlaylist(int id, String name) async {
    final body = await _send(
      () => _client.patch(
        Uri.parse('$server/api/playlists/$id'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({'name': name}),
      ),
    );
    return Playlist.fromJson(body as Map<String, dynamic>);
  }

  Future<void> deletePlaylist(int id) => _send(
    () => _client.delete(
      Uri.parse('$server/api/playlists/$id'),
      headers: headers,
    ),
  );

  Future<void> addSongToPlaylist(int playlistId, int songId) => _send(
    () => _client.post(
      Uri.parse('$server/api/playlists/$playlistId/songs'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'song_id': songId}),
    ),
  );

  Future<void> reorderPlaylist(int playlistId, List<int> songIds) => _send(
    () => _client.put(
      Uri.parse('$server/api/playlists/$playlistId/order'),
      headers: {...headers, 'Content-Type': 'application/json'},
      body: jsonEncode({'song_ids': songIds}),
    ),
  );

  Future<void> removeSongFromPlaylist(int playlistId, int songId) => _send(
    () => _client.delete(
      Uri.parse('$server/api/playlists/$playlistId/songs/$songId'),
      headers: headers,
    ),
  );

  Future<void> moveSong(int fromPlaylistId, int songId, int toPlaylistId) =>
      _send(
        () => _client.post(
          Uri.parse('$server/api/playlists/$fromPlaylistId/songs/$songId/move'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode({'to_playlist_id': toPlaylistId}),
        ),
      );

  /// Finds songs from a name, a YouTube link or a Spotify link.
  Future<SearchResults> search(String query) async {
    final body = await _send(
      () => _client.post(
        Uri.parse('$server/api/search'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({'q': query}),
      ),
      // Every song of a playlist is searched for, which adds up for long ones.
      timeout: const Duration(minutes: 15),
    );
    final json = body as Map<String, dynamic>;
    return SearchResults(
      [
        for (final song in json['songs'] as List)
          FoundSong.fromJson(song as Map<String, dynamic>),
      ],
      collection: json['collection'] as bool,
      bestMatch: json['best_match'] as bool? ?? false,
      missing: (json['missing'] as List?)?.cast<String>() ?? const [],
      partial: json['partial'] as bool? ?? false,
    );
  }

  Uri streamUri(Song song) => Uri.parse('$server/api/songs/${song.id}/stream');

  /// Includes the version, so an edited cover isn't hidden by a cached one.
  Uri coverUri(Song song) =>
      Uri.parse('$server/api/songs/${song.id}/cover?v=${song.version}');

  /// Embeds [image] (JPEG or PNG) as the cover of a song on the server.
  Future<void> uploadCover(int songId, Uint8List image) => _send(
    () => _client.put(
      Uri.parse('$server/api/songs/$songId/cover'),
      headers: {...headers, 'Content-Type': 'application/octet-stream'},
      body: image,
    ),
    timeout: const Duration(seconds: 30),
  );

  Uri playlistCoverUri(Playlist playlist) => Uri.parse(
    '$server/api/playlists/${playlist.id}/cover?v=${playlist.coverVersion}',
  );

  Future<void> uploadPlaylistCover(int playlistId, Uint8List image) => _send(
    () => _client.put(
      Uri.parse('$server/api/playlists/$playlistId/cover'),
      headers: {...headers, 'Content-Type': 'application/octet-stream'},
      body: image,
    ),
    timeout: const Duration(seconds: 30),
  );

  Future<void> deletePlaylistCover(int playlistId) => _send(
    () => _client.delete(
      Uri.parse('$server/api/playlists/$playlistId/cover'),
      headers: headers,
    ),
  );

  /// Downloads cover art from the internet. Returns null if that fails.
  Future<Uint8List?> fetchImage(String url) async {
    try {
      final response = await _client
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 15));
      final bytes = response.bodyBytes;
      if (response.statusCode != 200 ||
          bytes.isEmpty ||
          bytes.length > 2 << 20) {
        return null;
      }
      return bytes;
    } on Exception {
      return null;
    }
  }

  static Future<Object?> _send(
    Future<http.Response> Function() request, {
    String unauthorizedMessage = 'Please log in again',
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final http.Response response;
    try {
      response = await request().timeout(timeout);
    } on Exception {
      throw const ApiException('Could not reach the server');
    }
    if (response.statusCode == 401) {
      throw ApiException(unauthorizedMessage, unauthorized: true);
    }
    if (response.statusCode >= 300) {
      throw ApiException(
        _errorDetail(response) ?? 'Server error (${response.statusCode})',
        notFound: response.statusCode == 404,
      );
    }
    if (response.bodyBytes.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw const ApiException('That address is not a Vibify server');
    }
  }

  static String? _errorDetail(http.Response response) {
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body case {'detail': final String detail}) return detail;
    } on FormatException {
      // Not one of our own error responses.
    }
    return null;
  }
}
