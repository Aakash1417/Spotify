import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'desktop.dart';
import 'downloader.dart';
import 'player_widgets.dart';
import 'playlist_page.dart';

class AddSongsView extends StatefulWidget {
  const AddSongsView({
    super.key,
    required this.api,
    required this.downloader,
    this.autofocus = false,
  });

  final Api api;
  final Downloader downloader;
  final bool autofocus;

  @override
  State<AddSongsView> createState() => _AddSongsViewState();
}

class _AddSongsViewState extends State<AddSongsView> {
  final _input = TextEditingController();
  bool _searching = false;
  SearchResults _results = const SearchResults([]);
  Playlist? _targetPlaylist;
  String _message =
      'Type a song name, or paste a YouTube link or a Spotify song, album or '
      'playlist link.';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _openOnYouTube(FoundSong song) async {
    final url = 'https://www.youtube.com/watch?v=${song.id}';
    try {
      if (isWindows) {
        await openInBrowser(url);
      } else {
        await Downloader.channel.invokeMethod<void>('openUrl', {'url': url});
      }
    } on PlatformException {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('Could not open YouTube')));
    }
  }

  Future<void> _pickPlaylist() async {
    final picked = await showPlaylistPicker(
      context,
      widget.api,
      title: 'Save downloads to playlist',
    );
    if (picked != null && mounted) {
      setState(() => _targetPlaylist = picked);
    }
  }

  Future<void> _search() async {
    final input = _input.text.trim();
    if (input.isEmpty || _searching) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _searching = true;
      _results = const SearchResults([]);
    });
    var results = const SearchResults([]);
    var message = 'Nothing found';
    try {
      results = await widget.api.search(input);
    } on ApiException catch (e) {
      message = e.message;
    }
    if (!mounted) return;
    setState(() {
      _searching = false;
      _results = results;
      _message = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: TextField(
            controller: _input,
            autofocus: widget.autofocus,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            decoration: InputDecoration(
              hintText: 'Song name or link',
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: IconButton(
                tooltip: 'Search',
                icon: const Icon(Icons.search),
                onPressed: _search,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Row(
            children: [
              ActionChip(
                avatar: const Icon(Icons.queue_music, size: 18),
                label: Text(
                  _targetPlaylist == null
                      ? 'Playlist: None'
                      : 'Playlist: ${_targetPlaylist!.name}',
                ),
                onPressed: _pickPlaylist,
              ),
              if (_targetPlaylist != null)
                IconButton(
                  tooltip: 'Clear playlist',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: () => setState(() => _targetPlaylist = null),
                ),
            ],
          ),
        ),
        Expanded(
          child: _searching
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(),
                      if (_input.text.contains('/playlist/')) ...[
                        const SizedBox(height: 16),
                        const Text('Finding every song in the playlist…'),
                      ],
                    ],
                  ),
                )
              : _results.songs.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(32),
                  child: Text(_message, textAlign: TextAlign.center),
                )
              : ListenableBuilder(
                  listenable: widget.downloader,
                  builder: (context, _) => _buildResults(),
                ),
        ),
      ],
    );
  }

  Widget _buildResults() {
    final songs = _results.songs;
    final remaining = songs.where((s) => widget.downloader.canAdd(s.id));
    return Column(
      children: [
        if (_results.collection)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: FilledButton.icon(
              icon: const Icon(Icons.download),
              label: Text('Download best matches (${remaining.length})'),
              onPressed: remaining.isEmpty
                  ? null
                  : () {
                      for (final song in remaining.toList()) {
                        widget.downloader.add(
                          song,
                          playlistId: _targetPlaylist?.id,
                        );
                      }
                    },
            ),
          ),
        if (_results.partial)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Only the first 100 songs could be read. Search again to retry.',
            ),
          ),
        if (_results.missing.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Not found: ${_results.missing.join(', ')}',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: songs.length,
            itemBuilder: (context, i) =>
                _tile(songs[i], best: _results.bestMatch && i == 0),
          ),
        ),
      ],
    );
  }

  Widget _tile(FoundSong song, {required bool best}) {
    final status = widget.downloader.statusOf(song.id);
    return ListTile(
      leading: song.coverUrl == null
          ? null
          : SizedBox(
              width: 48,
              height: 48,
              child: Image.network(
                song.coverUrl!,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const Icon(Icons.music_note),
              ),
            ),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (best)
            Text(
              'Best match',
              style: TextStyle(
                color: Theme.of(context).colorScheme.primary,
                fontSize: 12,
                fontWeight: FontWeight.bold,
              ),
            ),
          Text(song.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        ],
      ),
      subtitle: Text(
        switch (status?.stage) {
          null => [
            song.artist,
            song.album,
            formatDuration(song.duration),
          ].where((s) => s.isNotEmpty).join(' · '),
          DownloadStage.waiting => 'Waiting…',
          DownloadStage.downloading => 'Downloading…',
          DownloadStage.uploading => 'Uploading to your server…',
          DownloadStage.done => 'Added to your songs',
          DownloadStage.failed => status!.error!,
        },
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Open on YouTube',
            icon: const Icon(Icons.open_in_new),
            onPressed: () => _openOnYouTube(song),
          ),
          switch (status?.stage) {
            null => const Icon(Icons.download),
            DownloadStage.waiting => const Icon(Icons.schedule),
            DownloadStage.done => const Icon(Icons.check),
            DownloadStage.failed => const Icon(Icons.refresh),
            _ => SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                value: status!.progress,
              ),
            ),
          },
        ],
      ),
      onTap: widget.downloader.canAdd(song.id)
          ? () => widget.downloader.add(song, playlistId: _targetPlaylist?.id)
          : null,
    );
  }
}
