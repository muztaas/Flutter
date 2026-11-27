import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/video_providers.dart';
import '../../domain/entities/video_file.dart';
import '../../domain/entities/video_player_item.dart';

class VideoPlaylistPanel extends StatelessWidget {
  const VideoPlaylistPanel({
    super.key,
    required this.items,
    required this.currentPath,
    required this.isChoosing,
    required this.chooser,
    required this.onAdd,
    required this.onSave,
    required this.onTapItem,
    required this.onRemoveItem,
    required this.onReorder,
    required this.onClosePlaylist,
    required this.onBackToPlaylist,
    required this.onCancelChooser,
    required this.onDoneChooser,
  });

  final List<VideoPlayerItem> items;
  final String currentPath;
  final bool isChoosing;
  final Widget chooser;
  final VoidCallback onAdd;
  final VoidCallback onSave;
  final ValueChanged<VideoPlayerItem> onTapItem;
  final ValueChanged<VideoPlayerItem> onRemoveItem;
  final void Function(int oldIndex, int newIndex) onReorder;
  final VoidCallback onClosePlaylist;
  final VoidCallback onBackToPlaylist;
  final VoidCallback onCancelChooser;
  final VoidCallback onDoneChooser;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface.withValues(alpha: 0.94),
      child: SafeArea(
        left: false,
        child: Column(
          children: [
            if (isChoosing)
              _buildChooserHeader(context)
            else
              _buildPlaylistHeader(context),
            Expanded(
              child: isChoosing
                  ? chooser
                  : items.isEmpty
                  ? const Center(child: Text('No videos in the playlist'))
                  : ReorderableListView.builder(
                      itemCount: items.length,
                      onReorderItem: onReorder,
                      buildDefaultDragHandles: false,
                      itemBuilder: (context, index) {
                        final item = items[index];
                        return _PlaylistRow(
                          key: ValueKey(item.path),
                          item: item,
                          index: index,
                          isCurrent: item.path == currentPath,
                          onTap: () => onTapItem(item),
                          onRemove: () => onRemoveItem(item),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlaylistHeader(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            'Playlist',
            style: Theme.of(context).textTheme.titleLarge,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        IconButton(
          tooltip: 'Add videos',
          onPressed: onAdd,
          icon: const Icon(Icons.add),
        ),
        IconButton(
          tooltip: 'Save playlist',
          onPressed: onSave,
          icon: const Icon(Icons.save_outlined),
        ),
        PopupMenuButton<String>(
          tooltip: 'Playlist options',
          onSelected: (_) => onClosePlaylist(),
          itemBuilder: (context) => const [
            PopupMenuItem(value: 'close', child: Text('Close playlist')),
          ],
          icon: const Icon(Icons.more_vert),
        ),
      ],
    ),
  );

  Widget _buildChooserHeader(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
    child: Row(
      children: [
        IconButton(
          tooltip: 'Back to playlist',
          onPressed: onBackToPlaylist,
          icon: const Icon(Icons.arrow_back),
        ),
        Expanded(
          child: Text(
            'Add',
            style: Theme.of(context).textTheme.titleMedium,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        TextButton(onPressed: onCancelChooser, child: const Text('Cancel')),
        FilledButton.tonal(onPressed: onDoneChooser, child: const Text('Done')),
      ],
    ),
  );
}

class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    super.key,
    required this.item,
    required this.index,
    required this.isCurrent,
    required this.onTap,
    required this.onRemove,
  });

  final VideoPlayerItem item;
  final int index;
  final bool isCurrent;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      minLeadingWidth: 48,
      horizontalTitleGap: 8,
      leading: _VideoPlaylistThumbnail(video: item.videoFile),
      title: Text(
        item.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: isCurrent
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurface,
        ),
      ),
      onTap: onTap,
      trailing: SizedBox(
        width: 76,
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
              onPressed: onRemove,
              icon: const Icon(Icons.close, size: 20),
            ),
          ],
        ),
      ),
    );
  }
}

class VideoPlaylistThumbnail extends StatelessWidget {
  const VideoPlaylistThumbnail({super.key, required this.video});

  final VideoFile? video;

  @override
  Widget build(BuildContext context) => _VideoPlaylistThumbnail(video: video);
}

class _VideoPlaylistThumbnail extends ConsumerStatefulWidget {
  const _VideoPlaylistThumbnail({required this.video});

  final VideoFile? video;

  @override
  ConsumerState<_VideoPlaylistThumbnail> createState() =>
      _VideoPlaylistThumbnailState();
}

class _VideoPlaylistThumbnailState
    extends ConsumerState<_VideoPlaylistThumbnail> {
  Future<Uint8List?>? _thumbnailFuture;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  @override
  void didUpdateWidget(covariant _VideoPlaylistThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.video?.relativePath != widget.video?.relativePath) {
      _loadThumbnail();
    }
  }

  void _loadThumbnail() {
    final video = widget.video;
    _thumbnailFuture = video == null ? null : _readThumbnail(video);
  }

  Future<Uint8List?> _readThumbnail(VideoFile video) async {
    try {
      final bytes = await ref
          .read(videoInformationProvider)
          .getThumbnail(video, width: 144, height: 81);
      return bytes == null ? null : Uint8List.fromList(bytes);
    } catch (error) {
      debugPrint('Could not generate a playlist thumbnail: $error');
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    const size = Size(64, 40);
    final future = _thumbnailFuture;
    if (future == null) {
      return SizedBox.fromSize(
        size: size,
        child: const Icon(Icons.video_file_outlined),
      );
    }
    return FutureBuilder<Uint8List?>(
      future: future,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) {
          return SizedBox.fromSize(
            size: size,
            child: const Icon(Icons.video_file_outlined),
          );
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.memory(
            bytes,
            width: size.width,
            height: size.height,
            cacheWidth: 144,
            cacheHeight: 81,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (context, error, stackTrace) => SizedBox.fromSize(
              size: size,
              child: const Icon(Icons.video_file_outlined),
            ),
          ),
        );
      },
    );
  }
}
