import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'library_store.dart';

/// The Sync button on the Settings tab, with its progress.
class SyncTile extends StatelessWidget {
  const SyncTile({super.key, required this.store});

  final LibraryStore store;

  Future<void> _choose(BuildContext context) async {
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _SyncChoice(store: store),
    );
    if (confirmed ?? false) await store.sync();
  }

  String _describe(SyncProgress? p) {
    if (p != null && p.running) {
      return p.total == 0 ? 'Checking…' : 'Syncing ${p.done} of ${p.total}';
    }
    if (p?.error != null) {
      return p!.total == 0
          ? p.error!
          : '${p.done} of ${p.total} synced. ${p.error}';
    }
    if (p != null) return 'Up to date: ${p.done} on this device';
    if (!store.hasSyncChoice) return 'Keep songs on this device';
    if (store.syncEverything) return 'Everything';
    final n = store.syncPlaylists.length;
    return '$n ${n == 1 ? 'playlist' : 'playlists'}';
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: store.progress,
      builder: (context, progress, _) {
        final running = progress?.running ?? false;
        return Column(
          children: [
            ListTile(
              leading: const Icon(Icons.sync),
              title: const Text('Sync'),
              subtitle: Text(_describe(progress)),
              trailing: IconButton(
                tooltip: 'Choose what to sync',
                icon: const Icon(Icons.tune),
                onPressed: running || store.library == null
                    ? null
                    : () => _choose(context),
              ),
              onTap: running || store.library == null
                  ? null
                  : () => store.hasSyncChoice ? store.sync() : _choose(context),
            ),
            if (running)
              LinearProgressIndicator(
                value: progress!.total == 0
                    ? null
                    : progress.done / progress.total,
              ),
          ],
        );
      },
    );
  }
}

class _SyncChoice extends StatefulWidget {
  const _SyncChoice({required this.store});

  final LibraryStore store;

  @override
  State<_SyncChoice> createState() => _SyncChoiceState();
}

class _SyncChoiceState extends State<_SyncChoice> {
  late final _library = widget.store.library!;
  late bool _everything = widget.store.syncEverything;
  // Leaves out playlists that have since been deleted.
  late final _playlists = {
    for (final p in _library.playlists)
      if (widget.store.syncPlaylists.contains(p.id)) p.id,
  };

  static String _size(Iterable<Song> songs) {
    final mb = songs.fold(0, (sum, s) => sum + s.size) / 1e6;
    final size = mb >= 1000
        ? '${(mb / 1000).toStringAsFixed(1)} GB'
        : '${mb.ceil()} MB';
    return '${songs.length} ${songs.length == 1 ? 'song' : 'songs'} · $size';
  }

  @override
  Widget build(BuildContext context) {
    final nothing = !_everything && _playlists.isEmpty;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            title: const Text('Everything'),
            subtitle: Text(_size(_library.songs)),
            value: _everything,
            onChanged: (v) => setState(() => _everything = v),
          ),
          const Divider(height: 1),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final p in _library.playlists)
                  CheckboxListTile(
                    title: Text(p.name),
                    subtitle: Text(_size(_library.songsOf(p.id))),
                    value: _everything || _playlists.contains(p.id),
                    onChanged: _everything
                        ? null
                        : (v) => setState(
                            () => v!
                                ? _playlists.add(p.id)
                                : _playlists.remove(p.id),
                          ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: FilledButton.icon(
              icon: Icon(nothing ? Icons.delete_outline : Icons.sync),
              label: Text(
                nothing ? 'Remove songs from this device' : 'Sync now',
              ),
              onPressed: () {
                widget.store.chooseSync(
                  everything: _everything,
                  playlists: _playlists,
                );
                Navigator.of(context).pop(true);
              },
            ),
          ),
        ],
      ),
    );
  }
}
