import 'package:flutter/material.dart';

import '../../core/providers/settings_provider.dart';
import '../../core/providers/video_providers.dart';
import '../../core/utils/file_name_comparator.dart';
import '../../domain/entities/video_file.dart';
import '../../domain/entities/video_folder.dart';
import '../../domain/entities/video_library_scan.dart';
import '../../domain/entities/video_playlist.dart';
import '../../domain/utils/file_visibility.dart';
import '../../domain/utils/shared_storage_scan_scope.dart';
import 'video_playlist_page.dart';

class VideoPlaylistLibraryChooser extends StatelessWidget {
  const VideoPlaylistLibraryChooser({
    super.key,
    required this.library,
    required this.folderPath,
    required this.currentVideo,
    required this.selectedPaths,
    required this.settings,
    required this.appSettings,
    required this.onGoUp,
    required this.onOpenFolder,
    required this.onToggleVideo,
  });

  final VideoLibraryScan library;
  final String folderPath;
  final VideoPlaylistEntry? currentVideo;
  final Set<String> selectedPaths;
  final VideoPageSettings settings;
  final AppSettings appSettings;
  final VoidCallback onGoUp;
  final ValueChanged<VideoFolder> onOpenFolder;
  final ValueChanged<VideoFile> onToggleVideo;

  @override
  Widget build(BuildContext context) {
    final visibleVideos =
        library.videos
            .where(
              (video) =>
                  FileVisibility.shouldShow(
                    path: _absolutePath(library.drive.path, video.relativePath),
                    isDirectory: false,
                    showHiddenFiles: settings.showHiddenFilesAndFolders,
                    blacklistedPaths: appSettings.blacklistedPaths,
                    whitelistedPaths: appSettings.whitelistedPaths,
                  ) &&
                  (!settings.recognizeNomedia || !video.isInsideNomedia) &&
                  (!appSettings.hideAndroidFoldersInCategoryPages ||
                      !SharedStorageScanScope.isInsideAndroidFolder(
                        video.relativePath,
                      )),
            )
            .toList()
          ..sort((left, right) => compareStorageNames(left.name, right.name));
    final foldersContainingVideos = <String>{};
    for (final video in visibleVideos) {
      var parent = video.parentRelativePath;
      while (parent.isNotEmpty) {
        foldersContainingVideos.add(parent);
        parent = _relativeParentPath(parent);
      }
    }
    final folders =
        library.folders
            .where(
              (folder) =>
                  _relativeParentPath(folder.relativePath) == folderPath &&
                  FileVisibility.shouldShow(
                    path: _absolutePath(
                      library.drive.path,
                      folder.relativePath,
                    ),
                    isDirectory: true,
                    showHiddenFiles: settings.showHiddenFilesAndFolders,
                    blacklistedPaths: appSettings.blacklistedPaths,
                    whitelistedPaths: appSettings.whitelistedPaths,
                  ) &&
                  (!settings.recognizeNomedia || !folder.isInsideNomedia) &&
                  (!appSettings.hideAndroidFoldersInCategoryPages ||
                      !SharedStorageScanScope.isInsideAndroidFolder(
                        folder.relativePath,
                      )) &&
                  foldersContainingVideos.contains(folder.relativePath),
            )
            .toList()
          ..sort((left, right) => compareStorageNames(left.name, right.name));
    final videos = visibleVideos
        .where((video) => video.parentRelativePath == folderPath)
        .toList();
    final current = currentVideo;
    if (current != null &&
        current.driveId == library.drive.id &&
        _relativeParentPath(current.relativePath) == folderPath &&
        !videos.any((video) => _playlistKey(video) == current.key)) {
      final currentFile = library.videos
          .where((video) => _playlistKey(video) == current.key)
          .firstOrNull;
      if (currentFile != null) videos.add(currentFile);
    }
    videos.sort((left, right) => compareStorageNames(left.name, right.name));
    return VideoPlaylistChooser(
      folderPath: folderPath,
      folders: folders,
      videos: videos,
      currentVideoPath: current?.key,
      selectedPaths: selectedPaths,
      onGoUp: onGoUp,
      onOpenFolder: onOpenFolder,
      onToggleVideo: onToggleVideo,
    );
  }
}

class VideoPlaylistChooser extends StatelessWidget {
  const VideoPlaylistChooser({
    super.key,
    required this.folderPath,
    required this.folders,
    required this.videos,
    required this.currentVideoPath,
    required this.selectedPaths,
    required this.onGoUp,
    required this.onOpenFolder,
    required this.onToggleVideo,
  });

  final String folderPath;
  final List<VideoFolder> folders;
  final List<VideoFile> videos;
  final String? currentVideoPath;
  final Set<String> selectedPaths;
  final VoidCallback onGoUp;
  final ValueChanged<VideoFolder> onOpenFolder;
  final ValueChanged<VideoFile> onToggleVideo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: EdgeInsets.zero,
      children: [
        if (folderPath.isNotEmpty)
          ListTile(
            dense: true,
            leading: const Icon(Icons.arrow_upward),
            title: const Text('..'),
            onTap: onGoUp,
          ),
        for (final folder in folders)
          ListTile(
            dense: true,
            leading: const Icon(Icons.folder_outlined),
            title: Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: theme.colorScheme.onSurface),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => onOpenFolder(folder),
          ),
        for (final video in videos)
          _ChooserVideoRow(
            key: ValueKey(_playlistKey(video)),
            video: video,
            isCurrent:
                _playlistKey(video) == currentVideoPath ||
                video.relativePath == currentVideoPath,
            isSelected:
                selectedPaths.contains(_playlistKey(video)) ||
                selectedPaths.contains(video.relativePath),
            onTap: () => onToggleVideo(video),
          ),
        if (folders.isEmpty && videos.isEmpty)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('No videos or folders here'),
          ),
      ],
    );
  }
}

String _playlistKey(VideoFile video) =>
    '${video.driveId}:${video.relativePath}';

String _absolutePath(String root, String relativePath) =>
    '${root.replaceAll(RegExp(r'[\\/]+$'), '')}/'
    '${relativePath.replaceAll('\\', '/')}';

String _relativeParentPath(String path) {
  final separator = path.lastIndexOf('/');
  return separator < 0 ? '' : path.substring(0, separator);
}

class _ChooserVideoRow extends StatelessWidget {
  const _ChooserVideoRow({
    super.key,
    required this.video,
    required this.isCurrent,
    required this.isSelected,
    required this.onTap,
  });

  final VideoFile video;
  final bool isCurrent;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textColor = isCurrent
        ? colors.error
        : isSelected
        ? colors.primary
        : colors.onSurface;
    return ListTile(
      dense: true,
      leading: VideoPlaylistThumbnail(video: video),
      title: Text(
        video.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: textColor),
      ),
      trailing: Icon(
        isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
        size: 20,
        color: isSelected ? colors.primary : colors.onSurfaceVariant,
      ),
      onTap: onTap,
    );
  }
}
