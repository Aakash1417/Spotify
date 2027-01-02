/// What the Windows app does itself where the phone app uses Android.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:just_audio/just_audio.dart';

/// Follows [defaultTargetPlatform], so tests run as Android on any computer.
bool get isWindows => defaultTargetPlatform == TargetPlatform.windows;

/// The volume chosen by the user on Windows (0..1), separate from per-song
/// loudness levelling.
final userVolume = ValueNotifier<double>(1.0);
double _trackGain = 1.0;
bool _applyingGain = false;

/// Sets the user's volume and applies the current song's loudness gain.
Future<void> setUserVolume(AudioPlayer player, double volume) {
  final clamped = volume.clamp(0.0, 1.0);
  userVolume.value = clamped;
  return _applyVolume(player);
}

/// Sets the current song's loudness multiplier (0..1) without moving the
/// user's volume slider.
Future<void> setTrackGain(AudioPlayer player, double gain) {
  final clamped = gain.clamp(0.0, 1.0);
  if ((_trackGain - clamped).abs() < 0.001) return Future.value();
  _trackGain = clamped;
  return _applyVolume(player);
}

Future<void> _applyVolume(AudioPlayer player) async {
  _applyingGain = true;
  try {
    await player.setVolume((userVolume.value * _trackGain).clamp(0.0, 1.0));
  } finally {
    _applyingGain = false;
  }
}

/// Restores the volume from last time and saves every change. Phones keep
/// their own volume, so only Windows needs this.
Future<void> rememberVolume(AudioPlayer player, Directory dir) async {
  final file = File('${dir.path}/volume');
  try {
    final saved = double.tryParse(file.readAsStringSync());
    if (saved != null) {
      userVolume.value = saved.clamp(0.0, 1.0);
      await _applyVolume(player);
    }
  } on FileSystemException {
    // Nothing saved yet.
  }
  void write(double volume) {
    try {
      file.writeAsStringSync('$volume');
    } on FileSystemException catch (error) {
      debugPrint('Could not save the volume: $error');
    }
  }

  userVolume.addListener(() => write(userVolume.value));
  player.volumeStream.listen((volume) {
    if (_applyingGain) return;
    write(volume);
  });
}

/// The colour (as ARGB) covering the most pixels across the images, or null if
/// none can be read. Similar shades count as one colour.
Future<int?> mostCommonColor(List<String> paths) =>
    compute(_mostCommonColor, paths);

int? _mostCommonColor(List<String> paths) {
  // For each group of shades: pixel count, then the red, green and blue totals.
  final groups = <int, List<int>>{};
  for (final path in paths) {
    img.Image? image;
    try {
      image = img.decodeImage(File(path).readAsBytesSync());
    } on Exception {
      continue;
    }
    if (image == null) continue;
    for (final pixel in img.copyResize(image, width: 64, height: 64)) {
      final r = (pixel.rNormalized * 255).round();
      final g = (pixel.gNormalized * 255).round();
      final b = (pixel.bNormalized * 255).round();
      final group = groups.putIfAbsent(
        (r >> 5) << 6 | (g >> 5) << 3 | b >> 5,
        () => [0, 0, 0, 0],
      );
      group[0]++;
      group[1] += r;
      group[2] += g;
      group[3] += b;
    }
  }
  if (groups.isEmpty) return null;
  final [count, r, g, b] = groups.values.reduce((a, b) => b[0] > a[0] ? b : a);
  return 0xFF000000 | (r ~/ count) << 16 | (g ~/ count) << 8 | b ~/ count;
}

/// Downloads songs with the yt-dlp and ffmpeg installed on this PC.
class DesktopYtDlp {
  static Future<void> _queue = Future.value();
  static Future<void>? _update;

  /// Returns the path of the finished MP3. Songs are downloaded one at a time.
  static Future<String> download(
    String id,
    void Function(double percent) onProgress,
  ) {
    final result = _queue.then((_) => _download(id, onProgress));
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  static Future<String> _download(
    String id,
    void Function(double percent) onProgress,
  ) async {
    // YouTube often breaks old versions, so update once each time the app runs.
    await (_update ??= _selfUpdate());
    final dir = await Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}spot-songs',
    ).create(recursive: true);
    final process = await _start([
      '--no-playlist',
      '--force-overwrites',
      '--socket-timeout',
      '30',
      '-f',
      'ba/b',
      '--extract-audio',
      '--audio-format',
      'mp3',
      '--audio-quality',
      '192K',
      '--newline',
      '--progress',
      '--progress-template',
      'download:SPOT %(progress._percent_str)s',
      '-o',
      '${dir.path}${Platform.pathSeparator}%(id)s.%(ext)s',
      'https://www.youtube.com/watch?v=$id',
    ]);
    final errors = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    await process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
          final match = RegExp(r'^SPOT\s+([\d.]+)%').firstMatch(line);
          if (match != null) onProgress(double.parse(match[1]!));
        });
    final code = await process.exitCode;
    final mp3 = File('${dir.path}${Platform.pathSeparator}$id.mp3');
    if (code != 0 || !mp3.existsSync()) {
      final message = await errors;
      debugPrint('yt-dlp failed ($code): $message');
      throw PlatformException(code: 'ytdlp', message: message);
    }
    return mp3.path;
  }

  static Future<Process> _start(List<String> arguments) async {
    try {
      return await Process.start('yt-dlp', arguments);
    } on ProcessException {
      throw PlatformException(
        code: 'missing',
        message: 'yt-dlp is not installed on this PC',
      );
    }
  }

  static Future<void> _selfUpdate() async {
    try {
      final process = await _start(['-U']);
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
      await process.exitCode.timeout(
        const Duration(minutes: 1),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
    } on PlatformException {
      // Reported by the download itself.
    }
  }
}

/// Opens [url] in the default browser.
Future<void> openInBrowser(String url) async {
  try {
    final result = await Process.run('rundll32', [
      'url.dll,FileProtocolHandler',
      url,
    ]);
    if (result.exitCode != 0) throw PlatformException(code: 'browser');
  } on ProcessException {
    throw PlatformException(code: 'browser');
  }
}

/// Android's picture picker shrinks covers itself. Windows hands over the
/// original file, which is often too big for the server.
Future<Uint8List> prepareCover(Uint8List bytes) async {
  if (!isWindows) return bytes;
  final shrunk = await compute(shrinkCover, bytes);
  if (shrunk == null) throw const FormatException('Not a picture');
  return shrunk;
}

/// A JPEG of at most 1000 pixels a side, or null if [bytes] isn't a picture.
Uint8List? shrinkCover(Uint8List bytes) {
  try {
    var image = img.decodeImage(bytes);
    if (image == null) return null;
    image = img.bakeOrientation(image);
    if (image.width > 1000 || image.height > 1000) {
      image = img.copyResize(
        image,
        width: image.width >= image.height ? 1000 : null,
        height: image.width >= image.height ? null : 1000,
        interpolation: img.Interpolation.average,
      );
    }
    return img.encodeJpg(image, quality: 88);
  } on Exception {
    return null;
  }
}
