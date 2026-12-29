import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:spot/desktop.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the volume is still set after reopening the app', () async {
    final dir = Directory.systemTemp.createTempSync('spot-volume');
    addTearDown(() => dir.deleteSync(recursive: true));

    final first = AudioPlayer();
    await rememberVolume(first, dir);
    expect(first.volume, 1.0);
    await first.setVolume(0.3);
    await pumpEventQueue();

    final second = AudioPlayer();
    await rememberVolume(second, dir);
    await pumpEventQueue();
    expect(second.volume, 0.3);
    expect(File('${dir.path}/volume').readAsStringSync(), '0.3');
  });
}
