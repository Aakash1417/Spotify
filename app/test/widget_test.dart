import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spot/add_songs_page.dart';
import 'package:spot/api.dart';
import 'package:spot/downloader.dart';
import 'package:spot/library_page.dart';
import 'package:spot/library_store.dart';
import 'package:spot/login_page.dart';
import 'package:spot/player_route.dart';
import 'package:spot/player_widgets.dart';

void main() {
  test('server addresses are normalized', () {
    expect(
      normalizeServer(' music.example.com/ '),
      'https://music.example.com',
    );
    expect(normalizeServer('http://10.0.0.2:8000'), 'http://10.0.0.2:8000');
    expect(() => normalizeServer(''), throwsA(isA<ApiException>()));
    expect(() => normalizeServer('ftp://x'), throwsA(isA<ApiException>()));
  });

  test('durations are formatted', () {
    expect(formatDuration(const Duration(seconds: 65)), '1:05');
    expect(formatDuration(const Duration(seconds: 3725)), '1:02:05');
  });

  test('login then list songs sends the token', () async {
    final client = MockClient((request) async {
      if (request.url.path == '/api/login') {
        expect(jsonDecode(request.body), {'username': 'me', 'password': 'pw'});
        return http.Response('{"token": "abc"}', 200);
      }
      expect(request.headers['Authorization'], 'Bearer abc');
      return http.Response.bytes(utf8.encode(_songsJson), 200);
    });
    final api = await Api.login('example.com', 'me', 'pw', client: client);
    final songs = (await api.library()).songs;
    expect(songs.first.title, 'Déjà Vu');
    expect(songs.first.duration, const Duration(milliseconds: 61500));
  });

  test('sign-up errors come from the server', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/api/signup');
      return http.Response('{"detail": "Already has an account"}', 403);
    });
    await expectLater(
      Api.login('example.com', 'me', 'pw', signUp: true, client: client),
      throwsA(
        isA<ApiException>().having(
          (e) => e.message,
          'message',
          'Already has an account',
        ),
      ),
    );
  });

  testWidgets('a song is downloaded, then uploaded', (tester) async {
    final mp3 = File('${Directory.systemTemp.createTempSync().path}/x.mp3')
      ..writeAsStringSync('audio');
    var downloads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      Downloader.channel,
      (call) async {
        expect(call.arguments, {'id': 'vid'});
        downloads++;
        return mp3.path;
      },
    );
    var online = false;
    http.Request? upload;
    http.Request? cover;
    final jpeg = Uint8List.fromList([0xff, 0xd8, 0xff, 1, 2]);
    final api = Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient((request) async {
        if (request.url.host == 'img.example') {
          return http.Response.bytes(jpeg, 200);
        }
        if (request.url.path == '/api/search') {
          expect(jsonDecode(request.body), {'q': 'a & b'});
          return http.Response(_searchJson, 200);
        }
        if (!online) return http.Response('', 503);
        if (request.url.path == '/api/songs/7/cover') {
          cover = request;
          return http.Response('', 204);
        }
        upload = request;
        return http.Response('{"id": 7}', 201);
      }),
    );
    await tester.runAsync(() async {
      final results = await api.search('a & b');
      expect(results.collection, isTrue);
      final song = results.songs.single;
      var added = 0;
      final downloader = Downloader(api, onAdded: () async => added++);

      await downloader.add(song);
      expect(downloader.statusOf('vid')!.stage, DownloadStage.failed);
      expect(added, 0);

      // Retrying uploads the same file without downloading it again.
      online = true;
      await downloader.add(song);
      expect(downloader.statusOf('vid')!.stage, DownloadStage.done);
      expect(added, 1);
      expect(downloads, 1);
      expect(mp3.existsSync(), isFalse);
      expect(upload!.body, 'audio');
      expect(cover!.bodyBytes, jpeg);
      expect(upload!.url.queryParameters, {
        'title': 'Song',
        'artist': 'Band',
        'album': 'LP',
        'source_id': 'vid',
      });
    });
  });

  testWidgets('the best match and missing songs are shown', (tester) async {
    var response = _searchJson.replaceFirst(
      'true',
      'false, "best_match": true',
    );
    final api = Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient((_) async => http.Response(response, 200)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AddSongsView(
            api: api,
            downloader: Downloader(api, onAdded: () async {}),
          ),
        ),
      ),
    );
    Future<void> search() async {
      await tester.enterText(find.byType(TextField), 'a link');
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
    }

    await search();
    expect(find.text('Best match'), findsOneWidget);

    response = _searchJson.replaceFirst(
      'true',
      'true, "partial": true, "missing": ["Lost"]',
    );
    await search();
    expect(find.text('Best match'), findsNothing);
    expect(find.text('Not found: Lost'), findsOneWidget);
    expect(find.text('Download best matches (1)'), findsOneWidget);
    expect(find.textContaining('Only the first 100'), findsOneWidget);
  });

  testWidgets('a failed login shows why', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: LoginPage(
          onLogin: (_) async {},
          login: (_, _, _, {signUp = false}) async =>
              throw const ApiException('Wrong username or password'),
        ),
      ),
    );
    await tester.tap(find.text('Log in'));
    await tester.pumpAndSettle();
    expect(find.text('Wrong username or password'), findsOneWidget);
  });

  testWidgets('the library lists and filters songs', (tester) async {
    await tester.pumpWidget(
      _library((request) async {
        return http.Response.bytes(utf8.encode(_songsJson), 200);
      }),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All songs'));
    await tester.pumpAndSettle();
    expect(find.text('Déjà Vu'), findsOneWidget);
    expect(find.text('Second'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'someone');
    await tester.pumpAndSettle();
    expect(find.text('Déjà Vu'), findsNothing);
    expect(find.text('Second'), findsOneWidget);
  });

  testWidgets('coming back to the app shows changes made elsewhere', (
    tester,
  ) async {
    var library = _songsJson;
    var online = true;
    await tester.pumpWidget(
      _library((request) async {
        if (!online) return http.Response('', 503);
        return http.Response.bytes(utf8.encode(library), 200);
      }),
    );
    await tester.pumpAndSettle();
    expect(find.text('Mix'), findsOneWidget);

    Future<void> comeBack() async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    }

    library = _songsJson.replaceFirst('"Mix"', '"Renamed elsewhere"');
    await comeBack();
    expect(find.text('Renamed elsewhere'), findsOneWidget);

    // Offline, the saved list stays and nothing is reported.
    online = false;
    await comeBack();
    expect(find.text('Renamed elsewhere'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Windows shows the library, songs and player together', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final size in const [Size(940, 600), Size(1600, 900)]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        _library(
          (_) async => http.Response.bytes(utf8.encode(_songsJson), 200),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Your Library'), findsOneWidget);
      expect(find.text('Déjà Vu'), findsOneWidget);
      expect(find.byTooltip('Next'), findsOneWidget);

      await tester.tap(find.text('Mix'));
      await tester.pumpAndSettle();
      expect(find.text('Playlist'), findsOneWidget);
      expect(find.text('Second'), findsOneWidget);
      expect(find.text('Déjà Vu'), findsNothing);

      await tester.tap(find.text('Search & add songs'));
      await tester.pumpAndSettle();
      expect(find.text('Song name or link'), findsOneWidget);

      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Log out'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('a song can be edited', (tester) async {
    Map<String, dynamic>? saved;
    await tester.pumpWidget(
      _library((request) async {
        if (request.method == 'PATCH') {
          expect(request.url.path, '/api/songs/1');
          saved = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response('', 204);
        }
        return http.Response.bytes(utf8.encode(_songsJson), 200);
      }),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All songs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Title'), 'New');
    await tester.scrollUntilVisible(
      find.byTooltip('End earlier'),
      100,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byTooltip('Start later'));
    await tester.pump();
    await tester.tap(find.byTooltip('End earlier'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(saved, {
      'title': 'New',
      'artist': 'Band',
      'album': '',
      'trim_start': 0.5,
      'trim_end': 61.0,
    });
    expect(find.text('Edit song'), findsNothing);
  });

  test('sync downloads, resumes, updates and removes songs', () async {
    final dir = Directory.systemTemp.createTempSync();
    final library = jsonDecode(_songsJson) as Map<String, dynamic>;
    final songs = library['songs'] as List;
    var broken = false;
    final fetched = <String>[];
    final api = Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient((request) async {
        final path = request.url.path;
        if (path == '/api/library') {
          return http.Response.bytes(utf8.encode(jsonEncode(library)), 200);
        }
        if (broken && path == '/api/songs/2/stream') {
          return http.Response('', 503);
        }
        fetched.add(path.substring('/api/songs/'.length));
        if (path == '/api/songs/2/cover') return http.Response('', 404);
        return http.Response('data', 200);
      }),
    );
    var store = LibraryStore(api, dir);
    await store.refresh();

    // Only the chosen playlist.
    store.chooseSync(everything: false, playlists: {4});
    await store.sync();
    expect(fetched, ['2/stream', '2/cover']);
    expect(store.audio(store.song(1)!), isNull);
    expect(store.audio(store.song(2)!)!.readAsStringSync(), 'data');
    expect(store.cover(store.song(2)!)!.lengthSync(), 0);

    // Everything, interrupted and then resumed after a restart.
    (songs[1] as Map)['audio_version'] = 9;
    store.chooseSync(everything: true, playlists: {});
    broken = true;
    await store.sync();
    expect(store.progress.value!.error, isNotNull);
    expect(store.progress.value!.done, 1);
    broken = false;
    fetched.clear();
    store = LibraryStore(api, dir);
    expect(store.library!.songs, hasLength(2));
    expect(store.syncEverything, isTrue);
    await store.sync();
    expect(fetched, ['2/stream']);
    expect(store.progress.value!.error, isNull);

    // An edit only fetches the cover again.
    fetched.clear();
    (songs[0] as Map)['version'] = 2;
    await store.sync();
    expect(fetched, ['1/cover']);

    // Songs deleted from the server are removed here too.
    songs.removeAt(0);
    await store.sync();
    final files = Directory('${dir.path}/library/files');
    expect(files.listSync(), hasLength(2));

    // Another server must not see this one's songs.
    final other = LibraryStore(
      Api(server: 'https://other.example', token: 'x'),
      dir,
    );
    expect(other.library, isNull);
    expect(files.listSync(), isEmpty);
  });

  test('covers are saved without syncing the songs', () async {
    final dir = Directory.systemTemp.createTempSync();
    final library = jsonDecode(_songsJson) as Map<String, dynamic>;
    final playlist = (library['playlists'] as List).single as Map;
    playlist['cover_version'] = 3;
    final fetched = <String>[];
    final api = Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient((request) async {
        final path = request.url.path;
        fetched.add(path);
        if (path == '/api/library') {
          return http.Response.bytes(utf8.encode(jsonEncode(library)), 200);
        }
        if (path == '/api/songs/2/cover') return http.Response('', 404);
        return http.Response('data', 200);
      }),
    );
    var store = LibraryStore(api, dir);
    await store.refresh();
    await store.saveCovers();
    expect(fetched, [
      '/api/library',
      '/api/playlists/4/cover',
      '/api/songs/1/cover',
      '/api/songs/2/cover',
    ]);

    // After a restart, everything is here without asking the server.
    fetched.clear();
    store = LibraryStore(api, dir);
    await store.saveCovers();
    expect(fetched, isEmpty);
    expect(store.cover(store.song(1)!)!.readAsStringSync(), 'data');
    expect(store.lacksCover(store.song(2)!), isTrue);
    expect(store.playlistCover(store.library!.playlists.single), isNotNull);
    expect(store.audio(store.song(1)!), isNull);

    // A changed cover replaces the old file, and syncing nothing keeps covers.
    playlist['cover_version'] = 4;
    await store.refresh();
    await store.saveCovers();
    await store.sync();
    expect(fetched.where((p) => p.endsWith('cover')), [
      '/api/playlists/4/cover',
    ]);
    expect(Directory('${dir.path}/library/files').listSync(), hasLength(3));
  });

  test('deleting a song needs the internet', () async {
    final dir = Directory.systemTemp.createTempSync();
    final library = jsonDecode(_songsJson) as Map<String, dynamic>;
    var online = true;
    final deletedOnServer = <int>[];
    final api = Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient((request) async {
        if (!online) return http.Response('', 503);
        if (request.method == 'DELETE' &&
            request.url.path.startsWith('/api/songs/')) {
          final id = int.parse(request.url.path.split('/').last);
          deletedOnServer.add(id);
          (library['songs'] as List).removeWhere((s) => (s as Map)['id'] == id);
          return http.Response('', 204);
        }
        if (request.url.path == '/api/library') {
          return http.Response.bytes(utf8.encode(jsonEncode(library)), 200);
        }
        return http.Response('data', 200);
      }),
    );
    final store = LibraryStore(api, dir);
    await store.refresh();

    // Offline: nothing changes here or on the server.
    online = false;
    await expectLater(
      store.deleteSong(store.song(2)!),
      throwsA(isA<ApiException>()),
    );
    expect(store.song(2), isNotNull);
    expect(store.pendingDeletes, isEmpty);
    expect(deletedOnServer, isEmpty);

    // Online: deleted on the server and removed here.
    online = true;
    await store.deleteSong(store.song(2)!);
    expect(deletedOnServer, [2]);
    expect(store.song(2), isNull);
  });

  testWidgets('swiping down closes the player', (tester) async {
    final page = find.byKey(const Key('page'));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              SwipeDownRoute(builder: (_) => const Scaffold(key: Key('page'))),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(page).dy, 0);

    // A small drag springs back, and a long one closes the page.
    await tester.timedDrag(
      page,
      const Offset(0, 100),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(page).dy, 0);
    await tester.timedDrag(
      page,
      const Offset(0, 400),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    expect(page, findsNothing);
  });

  testWidgets('an expired session logs out', (tester) async {
    var loggedOut = false;
    await tester.pumpWidget(
      _library(
        (_) async => http.Response('{}', 401),
        onLogout: () async => loggedOut = true,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(loggedOut, isTrue);
  });
}

Widget _library(
  MockClientHandler handler, {
  Future<void> Function()? onLogout,
}) => MaterialApp(
  home: LibraryPage(
    api: Api(
      server: 'https://example.com',
      token: 'abc',
      client: MockClient(handler),
    ),
    dataDir: Directory.systemTemp.createTempSync(),
    onLogout: onLogout ?? () async {},
  ),
);

const _searchJson = '''
{
  "collection": true,
  "songs": [
    {"id": "vid", "title": "Song", "artist": "Band", "album": "LP", "duration": 200, "cover": "https://img.example/c.jpg"}
  ]
}
''';

const _fields =
    '"size": 5, "version": 1, "audio_version": 1, "trim_start": 0, "trim_end": null';

const _songsJson =
    '''
{
  "songs": [
    {"id": 1, "title": "Déjà Vu", "artist": "Band", "album": "", "duration": 61.5, $_fields},
    {"id": 2, "title": "Second", "artist": "Someone", "album": "", "duration": 10, $_fields}
  ],
  "playlists": [{"id": 4, "name": "Mix", "song_count": 1, "song_ids": [2]}]
}
''';
