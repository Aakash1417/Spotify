import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:spot/api.dart';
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

  test('loudness gain only turns down songs louder than -14 LUFS', () {
    Song withLoudness(double? lufs) => Song(
      id: 1,
      title: 'T',
      artist: 'A',
      album: '',
      duration: const Duration(seconds: 60),
      loudness: lufs,
    );
    expect(withLoudness(null).loudnessGain, 1.0);
    expect(withLoudness(-18.0).loudnessGain, 1.0);
    expect(withLoudness(-14.0).loudnessGain, 1.0);
    // -8 LUFS is 6 dB louder than -14 LUFS -> ~0.5x linear volume.
    expect(withLoudness(-8.0).loudnessGain, closeTo(0.501, 0.01));
  });
}
