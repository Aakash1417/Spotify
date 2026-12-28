import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'api.dart';
import 'desktop.dart';

enum DownloadStage { waiting, downloading, uploading, done, failed }

class DownloadStatus {
  const DownloadStatus(this.stage, {this.progress, this.error});

  final DownloadStage stage;

  /// From 0 to 1, or null if not known.
  final double? progress;
  final String? error;
}

/// Downloads songs on this device and uploads them to the server.
class Downloader extends ChangeNotifier {
  Downloader(this._api, {required this.onAdded}) {
    channel.setMethodCallHandler(_onProgress);
  }

  /// Handled by YtDlp.kt on Android, which downloads one song at a time.
  static const channel = MethodChannel('spot/ytdlp');

  final Api _api;
  final Future<void> Function() onAdded;
  final _statuses = <String, DownloadStatus>{};

  /// Downloaded but not uploaded yet, so a retry only has to upload.
  final _files = <String, File>{};
  bool _disposed = false;

  DownloadStatus? statusOf(String id) => _statuses[id];

  bool canAdd(String id) =>
      _statuses[id] == null || _statuses[id]!.stage == DownloadStage.failed;

  Future<void> add(FoundSong song, {int? playlistId}) async {
    if (!canAdd(song.id)) return;
    _set(song.id, const DownloadStatus(DownloadStage.waiting));
    try {
      final mp3 = _files[song.id] ??= File(await _download(song.id));
      _set(song.id, const DownloadStatus(DownloadStage.uploading));
      final songId = await _api.upload(mp3, song);
      _files.remove(song.id);
      try {
        await mp3.delete();
      } on FileSystemException {
        // Still held open, by a virus scanner for example. It's only a
        // temporary file, and the song is safely on the server.
      }
      if (playlistId != null) {
        try {
          await _api.addSongToPlaylist(playlistId, songId);
        } on ApiException {
          // Song is already saved in the library.
        }
      }
      // The cover is optional: the song is already saved without it.
      final cover = song.coverUrl == null
          ? null
          : await _api.fetchImage(song.coverUrl!);
      if (cover != null) {
        try {
          await _api.uploadCover(songId, cover);
        } on ApiException {
          // Keep the song without its cover.
        }
      }
      _set(song.id, const DownloadStatus(DownloadStage.done));
      if (!_disposed) await onAdded();
    } on PlatformException catch (e) {
      final reason = e.code == 'missing'
          ? e.message!
          : 'YouTube download failed';
      _fail(song.id, '$reason. Tap to try again.');
    } on ApiException catch (e) {
      _fail(song.id, 'Upload failed: ${e.message}. Tap to try again.');
    } on FileSystemException {
      _files.remove(song.id);
      _fail(song.id, 'The downloaded file was lost. Tap to try again.');
    }
  }

  Future<String> _download(String id) async => isWindows
      ? DesktopYtDlp.download(id, (percent) => _progress(id, percent))
      : (await channel.invokeMethod<String>('download', {'id': id}))!;

  Future<void> _onProgress(MethodCall call) async {
    if (call.method != 'progress') return;
    final args = call.arguments as Map;
    _progress(args['id'] as String, (args['percent'] as num).toDouble());
  }

  void _progress(String id, double percent) {
    final stage = _statuses[id]?.stage;
    if (stage != DownloadStage.waiting && stage != DownloadStage.downloading) {
      return;
    }
    _set(
      id,
      DownloadStatus(
        DownloadStage.downloading,
        // At 100% it is still converting to MP3.
        progress: percent > 0 && percent < 100 ? percent / 100 : null,
      ),
    );
  }

  void _fail(String id, String error) =>
      _set(id, DownloadStatus(DownloadStage.failed, error: error));

  void _set(String id, DownloadStatus status) {
    if (_disposed) return;
    _statuses[id] = status;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
