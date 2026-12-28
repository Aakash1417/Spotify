// Plays real audio through the Windows backend, from files and over HTTP:
//   flutter test integration_test -d windows
//
// Every track has a different length, so the length the player reports shows
// which one is really playing, whatever the app believes.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:spot/windows_audio.dart';

const _tracks = 6;
int _seconds(int track) => 4 + track * 2;

/// A quiet tone as a WAV file.
Uint8List _wav(int seconds) {
  const rate = 8000;
  final samples = rate * seconds;
  final data = ByteData(44 + samples * 2);
  void text(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      data.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  text(0, 'RIFF');
  data.setUint32(4, 36 + samples * 2, Endian.little);
  text(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  text(36, 'data');
  data.setUint32(40, samples * 2, Endian.little);
  for (var i = 0; i < samples; i++) {
    data.setInt16(44 + i * 2, (i % 40 < 20) ? 200 : -200, Endian.little);
  }
  return data.buffer.asUint8List();
}

Future<void> _until(
  bool Function() done,
  String what, {
  int seconds = 15,
}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<void> _settle() => Future<void>.delayed(const Duration(seconds: 1));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  initWindowsAudio();

  late HttpServer server;
  late Directory dir;
  var unauthorized = 0;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('spot-playback');
    for (var i = 0; i < _tracks; i++) {
      File('${dir.path}/$i.audio').writeAsBytesSync(_wav(_seconds(i)));
    }
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      try {
        if (request.headers.value('authorization') != 'Bearer secret') {
          unauthorized++;
          response.statusCode = 401;
          return;
        }
        final file = File('${dir.path}/${request.uri.pathSegments.last}.audio');
        if (!file.existsSync()) {
          response.statusCode = 404;
          return;
        }
        final bytes = file.readAsBytesSync();
        var start = 0, end = bytes.length - 1;
        final range = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(request.headers.value('range') ?? '');
        if (range != null) {
          start = int.parse(range[1]!);
          if (range[2]!.isNotEmpty) end = int.parse(range[2]!);
          response.statusCode = 206;
          response.headers.set(
            'content-range',
            'bytes $start-$end/${bytes.length}',
          );
        }
        response.headers
          ..set('content-type', 'audio/wav')
          ..set('accept-ranges', 'bytes');
        response.contentLength = end - start + 1;
        response.add(Uint8List.sublistView(bytes, start, end + 1));
      } finally {
        await response.close().catchError((_) {});
      }
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // libmpv can hold a file a moment longer.
    }
  });

  Uri url(int track) =>
      Uri.parse('http://127.0.0.1:${server.port}/songs/$track');
  const headers = {'Authorization': 'Bearer secret'};

  /// Even tracks are synced files, odd ones are streamed.
  AudioSource source(int i) => i.isEven
      ? AudioSource.file('${dir.path}/$i.audio', tag: i)
      : AudioSource.uri(url(i), headers: headers, tag: i);

  testWidgets('playing, seeking, shuffle and repeat', (tester) async {
    await tester.runAsync(() async {
      final player = AudioPlayer();
      final errors = <PlayerException>[];
      final watching = player.errorStream.listen(errors.add);
      int current() => player.sequenceState.currentSource!.tag as int;

      /// The app's idea of the current track matches what is really playing.
      Future<void> check(int track, String when) async {
        await _until(
          () =>
              current() == track &&
              player.duration?.inSeconds == _seconds(track),
          'track $track $when (app says ${current()}, '
          'length ${player.duration})',
        );
      }

      await player.setAudioSources([
        for (var i = 0; i < _tracks; i++) source(i),
      ], initialIndex: 3);
      unawaited(player.play());
      await check(3, 'at the start');
      await _until(
        () => player.position > const Duration(milliseconds: 500),
        'the position to advance',
      );

      await player.seek(const Duration(seconds: 6));
      await _settle();
      expect(player.position.inSeconds, inInclusiveRange(6, 8));

      // Shuffling keeps the same song going from the same place.
      await player.shuffle();
      await player.setShuffleModeEnabled(true);
      await _settle();
      await check(3, 'after shuffling');
      expect(player.position.inSeconds, inInclusiveRange(7, 9));

      // Next follows the shuffled order, and reaches every song once.
      await player.setLoopMode(LoopMode.all);
      await player.pause();
      final order = player.effectiveIndices;
      expect(order.toSet(), hasLength(_tracks));
      var at = order.indexOf(3);
      for (var n = 0; n < _tracks; n++) {
        await player.seekToNext();
        at = (at + 1) % _tracks;
        await check(order[at], 'after Next while shuffled');
      }
      await player.seekToPrevious();
      at = (at - 1) % _tracks;
      await check(order[at], 'after Previous while shuffled');

      // A song that finishes moves on in the shuffled order.
      unawaited(player.play());
      await player.seek(player.duration! - const Duration(seconds: 1));
      await check(order[(at + 1) % _tracks], 'after the song before it ended');

      // Turning shuffle off while paused keeps the song, then goes in order.
      await player.pause();
      await player.seek(const Duration(seconds: 2));
      await _settle();
      final playing = current();
      await player.setShuffleModeEnabled(false);
      await _settle();
      await check(playing, 'after turning shuffle off');
      expect(player.position.inSeconds, inInclusiveRange(1, 3));
      await player.seekToNext();
      await check((playing + 1) % _tracks, 'after Next in order');

      // Without repeat, the last song finishes and playback stops.
      await player.setLoopMode(LoopMode.off);
      await player.seek(Duration.zero, index: _tracks - 1);
      await check(_tracks - 1, 'after jumping to the end');
      unawaited(player.play());
      await player.seek(player.duration! - const Duration(seconds: 1));
      await _until(
        () => player.processingState == ProcessingState.completed,
        'the list to finish',
      );

      expect(errors, isEmpty);
      expect(unauthorized, 0);
      await watching.cancel();
      await player.dispose();
    });
  });

  testWidgets('resuming, trimmed songs and a missing song', (tester) async {
    await tester.runAsync(() async {
      final player = AudioPlayer();
      final errors = <PlayerException>[];
      final watching = player.errorStream.listen(errors.add);

      // Restoring the last session loads a paused song part way through.
      for (final track in [4, 5]) {
        await player
            .setAudioSources(
              [for (var i = 0; i < _tracks; i++) source(i)],
              initialIndex: track,
              initialPosition: const Duration(seconds: 3),
            )
            .timeout(const Duration(seconds: 15));
        await _settle();
        expect(player.playing, isFalse);
        expect(player.position.inSeconds, inInclusiveRange(2, 4));
        // The app then turns shuffle back on, which must not lose the place.
        await player.setShuffleModeEnabled(true);
        await _settle();
        expect(player.sequenceState.currentSource!.tag, track);
        expect(player.duration!.inSeconds, _seconds(track));
        expect(player.position.inSeconds, inInclusiveRange(2, 4));
        await player.setShuffleModeEnabled(false);
        await _settle();
        unawaited(player.play());
        await _until(
          () => player.position > const Duration(milliseconds: 3800),
          'track $track to carry on',
        );
        expect(player.position.inSeconds, lessThan(8));
        await player.pause();
      }

      // A streamed, trimmed song: the login header must still be sent.
      await player.setAudioSources([
        ClippingAudioSource(
          child: AudioSource.uri(url(5), headers: headers),
          start: const Duration(seconds: 4),
          end: const Duration(seconds: 7),
          tag: 5,
        ),
      ]);
      unawaited(player.play());
      await _until(
        () => player.processingState == ProcessingState.completed,
        'the trimmed part to finish',
      );
      expect(unauthorized, 0);
      expect(errors, isEmpty);

      // A song deleted on another device is reported.
      await player
          .setAudioSources([AudioSource.uri(url(99), headers: headers)])
          .then((_) {}, onError: (_) {});
      await _until(() => errors.isNotEmpty, 'the error for a missing song');

      await watching.cancel();
      await player.dispose();
    });
  });
}
