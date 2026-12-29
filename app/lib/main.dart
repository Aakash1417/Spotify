import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:just_audio/just_audio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'audio_handler.dart';
import 'desktop.dart';
import 'library_page.dart';
import 'login_page.dart';
import 'window_chrome.dart';
import 'windows_audio.dart';

/// Filled in on the login screen. It can be changed there.
const defaultServer = 'https://40-233-103-217.sslip.io';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (isWindows) {
    initWindowsAudio();
    await initWindowChrome();
  }
  final handler = await AudioService.init(
    builder: SpotAudioHandler.new,
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.aakash.spot.audio',
      androidNotificationChannelName: 'Music playback',
      androidNotificationOngoing: true,
      androidNotificationIcon: 'drawable/ic_stat_spot',
    ),
  );
  final dataDir = await getApplicationSupportDirectory();
  if (isWindows) await rememberVolume(handler.player, dataDir);
  runApp(SpotApp(dataDir: dataDir, player: handler.player));
}

class SpotApp extends StatefulWidget {
  const SpotApp({super.key, required this.dataDir, required this.player});

  final Directory dataDir;
  final AudioPlayer player;

  @override
  State<SpotApp> createState() => _SpotAppState();
}

class _SpotAppState extends State<SpotApp> {
  static const _storage = FlutterSecureStorage();

  final _navigator = GlobalKey<NavigatorState>();
  bool _loading = true;
  Api? _api;
  String _lastServer = defaultServer;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    String? server, token;
    try {
      server = await _storage.read(key: 'server');
      token = await _storage.read(key: 'token');
    } on Exception {
      // Unreadable storage (e.g. after a phone restore): just log in again.
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _lastServer = server ?? defaultServer;
      if (server != null && token != null) {
        _api = Api(server: server, token: token);
      }
    });
  }

  Future<void> _loggedIn(Api api) async {
    await _storage.write(key: 'server', value: api.server);
    await _storage.write(key: 'token', value: api.token);
    if (!mounted) return;
    setState(() {
      _api = api;
      _lastServer = api.server;
    });
  }

  Future<void> _loggedOut() async {
    final api = _api;
    if (api == null) return;
    // Closes the player page if it is open on top.
    _navigator.currentState?.popUntil((route) => route.isFirst);
    setState(() => _api = null);
    unawaited(api.logout().catchError((_) {}));
    await _storage.delete(key: 'token');
  }

  @override
  Widget build(BuildContext context) {
    final api = _api;
    return MaterialApp(
      title: 'Vibify',
      navigatorKey: _navigator,
      debugShowCheckedModeBanner: false,
      builder: windowFrame,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1ED760),
          brightness: Brightness.dark,
        ).copyWith(primary: const Color(0xFF1ED760), onPrimary: Colors.black),
      ),
      home: _loading
          ? draggablePage(
              const Scaffold(body: Center(child: CircularProgressIndicator())),
            )
          : api == null
          ? draggablePage(
              LoginPage(initialServer: _lastServer, onLogin: _loggedIn),
            )
          : LibraryPage(
              api: api,
              dataDir: widget.dataDir,
              player: widget.player,
              onLogout: _loggedOut,
            ),
    );
  }
}
