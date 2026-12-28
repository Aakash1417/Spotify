/// What the Windows app does itself where the phone app uses Android.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

/// Follows [defaultTargetPlatform], so tests run as Android on any computer.
bool get isWindows => defaultTargetPlatform == TargetPlatform.windows;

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
