import 'dart:math';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'desktop.dart';
import 'library_store.dart';
import 'player_widgets.dart';

class EditSongPage extends StatefulWidget {
  const EditSongPage({
    super.key,
    required this.store,
    required this.song,
    required this.onPlay,
  });

  final LibraryStore store;
  final Song song;
  final Future<void> Function(List<Song> songs, int index) onPlay;

  @override
  State<EditSongPage> createState() => _EditSongPageState();
}

class _EditSongPageState extends State<EditSongPage> {
  static const _step = 500;
  static const _shortest = 1000;

  late final _title = TextEditingController(text: widget.song.title);
  late final _artist = TextEditingController(text: widget.song.artist);
  late final _album = TextEditingController(text: widget.song.album);
  late final int _full = widget.song.duration.inMilliseconds;
  late int _start = min(widget.song.trimStart.inMilliseconds, _full);
  late int _end = min(widget.song.trimEnd?.inMilliseconds ?? _full, _full);
  Uint8List? _cover;
  bool _saving = false;

  @override
  void dispose() {
    _title.dispose();
    _artist.dispose();
    _album.dispose();
    super.dispose();
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Song _edited({int? start}) => Song(
    id: widget.song.id,
    title: _title.text.trim(),
    artist: _artist.text.trim(),
    album: _album.text.trim(),
    duration: widget.song.duration,
    size: widget.song.size,
    version: widget.song.version,
    audioVersion: widget.song.audioVersion,
    trimStart: Duration(milliseconds: start ?? _start),
    trimEnd: _end >= _full ? null : Duration(milliseconds: _end),
  );

  Future<void> _pickCover() async {
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1000,
        maxHeight: 1000,
        imageQuality: 88,
      );
      if (picked == null) return;
      final bytes = await prepareCover(await picked.readAsBytes());
      if (mounted) setState(() => _cover = bytes);
    } on Exception {
      _snack('Could not open that picture');
    }
  }

  Future<void> _save() async {
    if (_title.text.trim().isEmpty) return _snack('Enter a title');
    setState(() => _saving = true);
    try {
      await widget.store.api.editSong(_edited());
      if (_cover != null) {
        await widget.store.api.uploadCover(widget.song.id, _cover!);
      }
      await widget.store.refresh();
      if (mounted) Navigator.of(context).pop();
    } on ApiException catch (e) {
      _snack(e.message);
      if (mounted) setState(() => _saving = false);
    }
  }

  void _setStart(int ms) =>
      setState(() => _start = ms.clamp(0, max(0, _end - _shortest)));

  void _setEnd(int ms) =>
      setState(() => _end = ms.clamp(min(_full, _start + _shortest), _full));

  static String _time(int ms) =>
      '${formatDuration(Duration(milliseconds: ms))}.${ms % 1000 ~/ 100}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Edit song'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Save'),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Center(
              child: SizedBox.square(
                dimension: 160,
                child: _cover == null
                    ? CoverArt(
                        store: widget.store,
                        songId: widget.song.id,
                        radius: 12,
                      )
                    : ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.memory(_cover!, fit: BoxFit.cover),
                      ),
              ),
            ),
            Center(
              child: TextButton.icon(
                icon: const Icon(Icons.image),
                label: const Text('Change cover'),
                onPressed: _saving ? null : _pickCover,
              ),
            ),
            for (final (label, controller) in [
              ('Title', _title),
              ('Artist', _artist),
              ('Album', _album),
            ])
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: TextField(
                  controller: controller,
                  textCapitalization: TextCapitalization.words,
                  decoration: InputDecoration(
                    labelText: label,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
            if (_full > _shortest) ..._buildTrim(context),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildTrim(BuildContext context) => [
    const SizedBox(height: 24),
    Text('Trim', style: Theme.of(context).textTheme.titleMedium),
    const Text(
      'Saving cuts the song to the part between these. This can\'t be undone.',
    ),
    RangeSlider(
      max: _full.toDouble(),
      values: RangeValues(_start.toDouble(), _end.toDouble()),
      onChanged: (v) {
        if (v.start.round() != _start) _setStart(v.start.round());
        if (v.end.round() != _end) _setEnd(v.end.round());
      },
    ),
    _trimRow('Start', _start, _setStart, () => widget.onPlay([_edited()], 0)),
    _trimRow(
      'End',
      _end,
      _setEnd,
      // Plays the last few seconds, to hear where it stops.
      () => widget.onPlay([_edited(start: max(_start, _end - 5000))], 0),
    ),
    if (_start > 0 || _end < _full)
      TextButton(
        onPressed: () => setState(() {
          _start = 0;
          _end = _full;
        }),
        child: const Text('Use the whole song'),
      ),
  ];

  Widget _trimRow(
    String label,
    int value,
    void Function(int) onChanged,
    VoidCallback onPlay,
  ) => Row(
    children: [
      SizedBox(width: 48, child: Text(label)),
      IconButton(
        tooltip: '$label earlier',
        icon: const Icon(Icons.remove),
        onPressed: () => onChanged(value - _step),
      ),
      Text(_time(value)),
      IconButton(
        tooltip: '$label later',
        icon: const Icon(Icons.add),
        onPressed: () => onChanged(value + _step),
      ),
      const Spacer(),
      TextButton.icon(
        icon: const Icon(Icons.play_arrow),
        label: Text('Hear ${label.toLowerCase()}'),
        onPressed: onPlay,
      ),
    ],
  );
}
