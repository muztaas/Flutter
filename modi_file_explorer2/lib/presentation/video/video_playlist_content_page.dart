import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/file_type_categories_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/providers/storage_providers.dart';
import '../../core/providers/video_providers.dart';
import '../../domain/entities/video_file.dart';
import '../../domain/entities/video_library_scan.dart';
import '../../domain/entities/video_player_item.dart';
import '../../domain/entities/video_playlist.dart';
import '../../domain/entities/video_index_record.dart';
import 'video_playlist_chooser.dart';
import 'video_playlist_page.dart';

class VideoPlaylistContentPage extends ConsumerStatefulWidget {
  const VideoPlaylistContentPage({
    super.key,
    required this.playlist,
    required this.library,
    required this.settings,
    required this.appSettings,
    required this.onChanged,
    required this.onPlay,
  });

  final VideoPlaylist playlist;
  final VideoLibraryScan? library;
  final VideoPageSettings settings;
  final AppSettings appSettings;
  final ValueChanged<List<VideoPlaylistEntry>> onChanged;
  final Future<void> Function(
    List<VideoPlayerItem> items,
    int index,
    bool resumePlaylistPosition,
  )
  onPlay;

  @override
  ConsumerState<VideoPlaylistContentPage> createState() =>
      _VideoPlaylistContentPageState();
}

class _VideoPlaylistContentPageState
    extends ConsumerState<VideoPlaylistContentPage> {
  late List<VideoPlaylistEntry> _entries;
  late Future<List<_ResolvedPlaylistVideo>> _videosFuture;
  bool _choosing = false;
  String _chooserFolderPath = '';
  Set<String> _selectedPaths = {};
  VideoPlaylistEntry? _chooserCurrentVideo;

  @override
  void initState() {
    super.initState();
    _entries = List.of(widget.playlist.videos);
    _videosFuture = _resolveEntries(_entries);
  }

  @override
  void didUpdateWidget(covariant VideoPlaylistContentPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playlist.id != widget.playlist.id ||
        !_sameEntries(oldWidget.playlist.videos, widget.playlist.videos)) {
      _entries = List.of(widget.playlist.videos);
      _videosFuture = _resolveEntries(_entries);
    }
  }

  bool _sameEntries(
    List<VideoPlaylistEntry> left,
    List<VideoPlaylistEntry> right,
  ) =>
      left.length == right.length &&
      List.generate(
        left.length,
        (index) => index,
      ).every((index) => left[index].key == right[index].key);

  Future<List<_ResolvedPlaylistVideo>> _resolveEntries(
    List<VideoPlaylistEntry> entries,
  ) async {
    final drives = await ref
        .read(storageRepositoryProvider)
        .listStorageDevices(includeUsage: false);
    final extensions = ref
        .read(fileTypeCategoriesProvider)
        .where((category) => category.name == 'Video')
        .expand((category) => category.extensions)
        .toSet();
    return Future.wait(
      entries.map((entry) async {
        final drive = drives
            .where((item) => item.id == entry.driveId)
            .firstOrNull;
        if (drive == null) {
          return _ResolvedPlaylistVideo(entry: entry);
        }
        final path = _absolutePath(drive.path, entry.relativePath);
        final video = await ref.read(resolveVideoFileProvider)(
          path: path,
          extensions: extensions,
        );
        final record = video == null
            ? null
            : await ref
                  .read(videoInformationProvider)
                  .getCachedInformation(video);
        return _ResolvedPlaylistVideo(
          entry: entry,
          video: video,
          record: record,
          absolutePath: path,
        );
      }),
    );
  }

  void _openChooser() {
    final library = widget.library;
    if (library == null) {
      _showMessage('The Video library is not available');
      return;
    }
    final current =
        _entries
            .where(
              (entry) =>
                  entry.driveId == widget.playlist.currentDriveId &&
                  entry.relativePath == widget.playlist.currentRelativePath,
            )
            .firstOrNull ??
        _entries.firstOrNull;
    setState(() {
      _chooserFolderPath =
          current != null && current.driveId == library.drive.id
          ? _parentPath(current.relativePath)
          : '';
      _chooserCurrentVideo = current;
      _selectedPaths = {for (final entry in _entries) entry.key};
      _choosing = true;
    });
  }

  void _finishChooser({required bool apply}) {
    if (!apply) {
      setState(() => _choosing = false);
      return;
    }
    final library = widget.library;
    if (library == null) return;
    final selectedEntries = <VideoPlaylistEntry>[];
    final seen = <String>{};
    for (final entry in _entries) {
      if (_selectedPaths.contains(entry.key) && seen.add(entry.key)) {
        selectedEntries.add(entry);
      }
    }
    for (final video in library.videos) {
      final entry = VideoPlaylistEntry(
        driveId: video.driveId,
        relativePath: video.relativePath,
      );
      if (_selectedPaths.contains(entry.key) && seen.add(entry.key)) {
        selectedEntries.add(entry);
      }
    }
    _changeEntries(selectedEntries);
    setState(() => _choosing = false);
  }

  void _changeEntries(List<VideoPlaylistEntry> entries) {
    setState(() {
      _entries = List.of(entries);
      _videosFuture = _resolveEntries(_entries);
    });
    widget.onChanged(List.unmodifiable(entries));
  }

  void _reorder(int oldIndex, int newIndex) {
    final reordered = List<VideoPlaylistEntry>.of(_entries);
    final moved = reordered.removeAt(oldIndex);
    reordered.insert(newIndex, moved);
    _changeEntries(reordered);
  }

  Future<void> _playAt(int index, {bool resumePlaylistPosition = true}) async {
    final resolved = await _videosFuture;
    if (!mounted) return;
    final available = <(int, _ResolvedPlaylistVideo)>[
      for (var itemIndex = 0; itemIndex < resolved.length; itemIndex++)
        if (resolved[itemIndex].video != null) (itemIndex, resolved[itemIndex]),
    ];
    final target = available.indexWhere((item) => item.$1 == index);
    if (target < 0 && (index >= resolved.length || index < 0)) return;
    if (target < 0 && index != 0) {
      _showMessage('Could not locate "${_entryName(resolved[index].entry)}"');
      return;
    }
    if (available.isEmpty) {
      _showMessage('No videos in this playlist are available');
      return;
    }
    if (resolved.any((item) => item.video == null)) {
      _showMessage('Unavailable videos were skipped');
    }
    final items = [
      for (final (_, item) in available)
        VideoPlayerItem.fromVideoFile(
          item.video!,
          absolutePath: item.absolutePath,
          knownInformation: item.record?.information,
        ),
    ];
    await widget.onPlay(items, target < 0 ? 0 : target, resumePlaylistPosition);
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (_choosing) {
      final library = widget.library;
      return Column(
        children: [
          Row(
            children: [
              IconButton(
                tooltip: 'Back to playlist',
                onPressed: () => setState(() => _choosing = false),
                icon: const Icon(Icons.arrow_back),
              ),
              const Expanded(child: Text('Add videos')),
              TextButton(
                onPressed: () => _finishChooser(apply: false),
                child: const Text('Cancel'),
              ),
              FilledButton.tonal(
                onPressed: () => _finishChooser(apply: true),
                child: const Text('Done'),
              ),
            ],
          ),
          Expanded(
            child: library == null
                ? const Center(child: Text('Video library is unavailable'))
                : VideoPlaylistLibraryChooser(
                    library: library,
                    folderPath: _chooserFolderPath,
                    currentVideo: _chooserCurrentVideo,
                    selectedPaths: _selectedPaths,
                    settings: widget.settings,
                    appSettings: widget.appSettings,
                    onGoUp: () => setState(() {
                      final slash = _chooserFolderPath.lastIndexOf('/');
                      _chooserFolderPath = slash < 0
                          ? ''
                          : _chooserFolderPath.substring(0, slash);
                    }),
                    onOpenFolder: (folder) => setState(
                      () => _chooserFolderPath = folder.relativePath,
                    ),
                    onToggleVideo: (video) {
                      final key = VideoPlaylistEntry(
                        driveId: video.driveId,
                        relativePath: video.relativePath,
                      ).key;
                      setState(() {
                        if (!_selectedPaths.add(key)) {
                          _selectedPaths.remove(key);
                        }
                      });
                    },
                  ),
          ),
        ],
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.playlist.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              IconButton(
                tooltip: 'Add videos',
                onPressed: _openChooser,
                icon: const Icon(Icons.add),
              ),
              FilledButton.tonalIcon(
                onPressed: _entries.isEmpty
                    ? null
                    : () => _playAt(0, resumePlaylistPosition: false),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Play all'),
              ),
            ],
          ),
        ),
        Expanded(
          child: FutureBuilder<List<_ResolvedPlaylistVideo>>(
            future: _videosFuture,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: Text('Could not load playlist: ${snapshot.error}'),
                );
              }
              if (!snapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final videos = snapshot.data!;
              if (videos.isEmpty) {
                return const Center(child: Text('No videos in this playlist'));
              }
              return ReorderableListView.builder(
                itemCount: videos.length,
                onReorderItem: _reorder,
                buildDefaultDragHandles: false,
                itemBuilder: (context, index) {
                  final item = videos[index];
                  final video = item.video;
                  return ListTile(
                    key: ValueKey(item.entry.key),
                    leading: VideoPlaylistThumbnail(video: video),
                    title: Text(
                      video?.name ?? _entryName(item.entry),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      item.record?.information?.durationMilliseconds == null
                          ? '—'
                          : _formatDuration(
                              item.record!.information!.durationMilliseconds!,
                            ),
                    ),
                    onTap: video == null ? null : () => _playAt(index),
                    trailing: SizedBox(
                      width: 92,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ReorderableDragStartListener(
                            index: index,
                            child: const SizedBox(
                              width: 36,
                              height: 48,
                              child: Icon(Icons.drag_handle),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Remove from playlist',
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              final next = List<VideoPlaylistEntry>.of(_entries)
                                ..removeAt(index);
                              _changeEntries(next);
                            },
                            icon: const Icon(Icons.close, size: 20),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ResolvedPlaylistVideo {
  const _ResolvedPlaylistVideo({
    required this.entry,
    this.video,
    this.record,
    this.absolutePath,
  });

  final VideoPlaylistEntry entry;
  final VideoFile? video;
  final VideoIndexRecord? record;
  final String? absolutePath;
}

String _absolutePath(String root, String relativePath) =>
    '${root.replaceAll(RegExp(r'[\\/]+$'), '')}/'
    '${relativePath.replaceAll('\\', '/')}';

String _entryName(VideoPlaylistEntry entry) {
  final separator = entry.relativePath.lastIndexOf('/');
  return entry.relativePath.substring(separator + 1);
}

String _parentPath(String path) {
  final separator = path.lastIndexOf('/');
  return separator < 0 ? '' : path.substring(0, separator);
}

String _formatDuration(int milliseconds) {
  final duration = Duration(milliseconds: milliseconds);
  final hours = duration.inHours;
  final minutes = duration.inMinutes.remainder(60);
  final seconds = duration.inSeconds.remainder(60);
  return hours > 0
      ? '$hours:${minutes.toString().padLeft(2, '0')}:'
            '${seconds.toString().padLeft(2, '0')}'
      : '$minutes:${seconds.toString().padLeft(2, '0')}';
}
