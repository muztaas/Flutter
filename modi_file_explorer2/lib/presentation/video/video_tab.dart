import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/constants/selection_long_press_delay.dart';
import '../../core/filesystem/file_change_notifier.dart';
import '../../core/filesystem/refresh_coordinator.dart';
import '../../core/providers/search_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/providers/storage_providers.dart';
import '../../core/providers/file_type_categories_provider.dart';
import '../../core/providers/video_providers.dart';
import '../../core/utils/file_name_comparator.dart';
import '../../core/utils/font_scaled_spacing.dart';
import '../../core/utils/display_file_name.dart';
import '../../core/utils/file_type_colors.dart';
import '../../core/utils/format_bytes.dart';
import '../../core/utils/time_format.dart';
import '../../domain/entities/search_result.dart';
import '../../domain/entities/search_scope.dart';
import '../../domain/entities/video_file.dart';
import '../../domain/entities/video_folder.dart';
import '../../domain/entities/video_index_record.dart';
import '../../domain/entities/video_library_scan.dart';
import '../../domain/entities/video_information.dart';
import '../../domain/entities/video_path_properties.dart';
import '../../domain/entities/video_status_target.dart';
import '../../domain/entities/video_player_item.dart';
import '../../domain/entities/video_playlist.dart';
import '../../domain/utils/file_visibility.dart';
import '../../domain/utils/shared_storage_scan_scope.dart';
import '../common/marquee_text.dart';
import '../common/name_entry_dialog.dart';
import '../common/open_video_file.dart';
import '../common/content_sized_menu.dart';
import 'video_settings_page.dart';
import 'video_playlist_content_page.dart';
import 'widgets/video_sort_picker.dart';

class VideoTab extends ConsumerStatefulWidget {
  const VideoTab({
    super.key,
    required this.sessionId,
    required this.initialDriveId,
    required this.initialRelativePath,
    required this.onLocationChanged,
    this.storagePermissionCheck,
    this.openStorageSettings,
  });

  final String sessionId;
  final String? initialDriveId;
  final String initialRelativePath;
  final ValueChanged<({String driveId, String relativePath})> onLocationChanged;
  final Future<bool> Function()? storagePermissionCheck;
  final Future<void> Function()? openStorageSettings;

  @override
  VideoTabState createState() => VideoTabState();
}

class VideoTabState extends ConsumerState<VideoTab>
    with AutomaticKeepAliveClientMixin<VideoTab> {
  static const _storageChannel = MethodChannel(
    'modi_file_explorer2/storage_volumes',
  );

  bool _initialLoadStarted = false;
  bool _isScrolling = false;
  bool _isMenuOpen = false;
  bool _selectionMode = false;
  bool _showVideoSettings = false;
  bool _openPlayerSettingsRequested = false;
  VideoPlaylist? _openedPlaylist;
  final Map<String, Future<String>> _playlistSummaryFutures = {};

  void _handlePlayerSettingsRequest() {
    if (!mounted) return;
    setState(() {
      _showVideoSettings = true;
      _openPlayerSettingsRequested = true;
    });
    ref.read(videoPlayerSettingsRequestProvider.notifier).state = 0;
  }

  final ScrollController _itemsScrollController = ScrollController();
  final Set<String> _selectedPaths = {};
  List<VideoStatusTarget> _pendingCopyTargets = [];
  List<VideoFile> _pendingCutVideos = [];
  bool _pendingTargetsAreCut = false;
  late final StreamSubscription<FileChangeEvent> _fileChangeSubscription;
  final List<FileChange> _pendingFileChanges = [];
  bool _applyingFileChanges = false;
  final Object _refreshOwner = Object();
  final GlobalKey _menuButtonKey = GlobalKey();
  final Map<String, GlobalKey> _folderRowKeys = {};
  final Map<String, GlobalKey> _videoRowKeys = {};
  List<Object>? _stableEntries;
  _VideoListingData? _memoizedListing;
  VideoLibraryScan? _memoizedSourceLibrary;
  Map<String, VideoIndexRecord>? _memoizedSourceStatusRecords;
  VideoLibraryScan? _pendingLibrary;
  _VisibilitySettingsKey? _pendingVisibilityKey;
  Map<String, VideoIndexRecord>? _pendingStatusRecords;
  bool _listingBuildPending = false;
  int _listingBuildGeneration = 0;
  Object? _listingError;
  bool _permissionPromptVisible = false;
  bool _permissionPromptScheduled = false;
  final Map<String, List<Object>> _sortedEntriesByKey = {};

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _listingBuildGeneration++;
    unawaited(_fileChangeSubscription.cancel());
    RefreshCoordinator.instance.cancelOwner(_refreshOwner);
    _itemsScrollController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialLoadStarted) return;
    _initialLoadStarted = true;
    _fileChangeSubscription = FileChangeNotifier.instance.changes.listen(
      _queueFileChanges,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadInitial();
    });
  }

  Future<bool> _hasStoragePermission() async {
    final permissionCheck = widget.storagePermissionCheck;
    if (permissionCheck != null) return permissionCheck();
    try {
      final sdkVersion = (await DeviceInfoPlugin().androidInfo).version.sdkInt;
      if (sdkVersion >= 30) {
        return (await Permission.manageExternalStorage.status).isGranted;
      }
      final storage = await Permission.storage.status;
      return storage.isGranted || storage.isLimited;
    } on PlatformException catch (error) {
      debugPrint('Could not check Android storage access: $error');
      return false;
    } on MissingPluginException catch (error) {
      debugPrint('Android storage access checker is unavailable: $error');
      return false;
    }
  }

  Future<void> _loadInitial() async {
    final settingsController = ref.read(videoPageSettingsProvider.notifier);
    final controller = ref.read(videoTabProvider(widget.sessionId).notifier);
    try {
      await settingsController.ready;
      final permissionGranted = await _hasStoragePermission();
      await controller.load(
        permissionGranted: permissionGranted,
        initialDriveId: widget.initialDriveId,
        initialRelativePath: widget.initialRelativePath,
        settings: ref.read(videoPageSettingsProvider),
      );
      final loadedState = ref.read(videoTabProvider(widget.sessionId));
      if (ref.read(appSettingsProvider).hideAndroidFoldersInCategoryPages &&
          SharedStorageScanScope.isInsideAndroidFolder(
            loadedState.folderPath,
          )) {
        controller.returnToRoot();
      }
      _reportLocation();
      if (!permissionGranted) _showStoragePermissionPrompt();
    } catch (error) {
      controller.reportFailure(error);
    }
  }

  Future<void> _showStoragePermissionPrompt() async {
    if (!mounted || _permissionPromptVisible || _permissionPromptScheduled) {
      return;
    }
    _permissionPromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _permissionPromptScheduled = false;
      if (!mounted || _permissionPromptVisible) return;
      unawaited(_presentStoragePermissionPrompt());
    });
  }

  Future<void> _presentStoragePermissionPrompt() async {
    if (!mounted || _permissionPromptVisible) return;
    _permissionPromptVisible = true;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Storage access required'),
          content: const Text(
            'Allow storage access so the Videos page can scan and display '
            'video files on this device.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(dialogContext).pop();
                await _openStorageSettings();
              },
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
    } finally {
      _permissionPromptVisible = false;
    }
  }

  Future<void> _openStorageSettings() async {
    final settingsOpener = widget.openStorageSettings;
    if (settingsOpener != null) {
      await settingsOpener();
      return;
    }
    try {
      await _storageChannel.invokeMethod<bool>('openStorageAccessSettings');
    } on PlatformException {
      await openAppSettings();
    } on MissingPluginException {
      await openAppSettings();
    }
  }

  Future<void> _refresh() async {
    _playlistSummaryFutures.clear();
    final controller = ref.read(videoTabProvider(widget.sessionId).notifier);
    try {
      final permissionGranted = await _hasStoragePermission();
      final current = ref.read(videoTabProvider(widget.sessionId));
      final driveId = current.library?.drive.id ?? widget.initialDriveId;
      final locationAdjusted = await RefreshCoordinator.instance.run<bool>(
        scope: 'video:${widget.sessionId}:${driveId ?? 'internal'}',
        owner: _refreshOwner,
        priority: RefreshPriority.visiblePage,
        work: (token) async {
          token.throwIfCancelled();
          final adjusted = await controller.refresh(
            permissionGranted: permissionGranted,
            settings: ref.read(videoPageSettingsProvider),
          );
          return RefreshWorkResult(adjusted);
        },
      );
      if (locationAdjusted && mounted) {
        _reportLocation();
        _showMessage('This folder is no longer available. Showing its parent.');
      }
      if (!permissionGranted) _showStoragePermissionPrompt();
    } on RefreshCancelled {
      return;
    } catch (error) {
      controller.reportFailure(error);
    }
  }

  void _reportLocation() {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final library = state.library;
    if (library == null) return;
    widget.onLocationChanged((
      driveId: library.drive.id,
      relativePath: state.folderPath,
    ));
  }

  Future<bool> handleWillPop() async {
    if (_openedPlaylist != null) {
      setState(() => _openedPlaylist = null);
      return true;
    }
    if (_showVideoSettings) {
      setState(() => _showVideoSettings = false);
      return true;
    }
    if (_selectionMode) {
      _exitSelection();
      return true;
    }
    if (ref.read(videoPageSettingsProvider).viewMode == 'files') return false;
    final state = ref.read(videoTabProvider(widget.sessionId));
    if (state.pathSegments.isEmpty) return false;
    _navigateUp();
    return true;
  }

  void _navigateUp() {
    final state = ref.read(videoTabProvider(widget.sessionId));
    if (state.pathSegments.isEmpty) return;
    final settings = ref.read(videoPageSettingsProvider);
    final controller = ref.read(videoTabProvider(widget.sessionId).notifier);
    final leftFolder = state.folderPath;
    final navigationTimer = Stopwatch()..start();
    if (settings.viewMode == 'allFolders') {
      controller.returnToRoot();
    } else {
      controller.goUp();
    }
    _stableEntries = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (kDebugMode) {
        debugPrint(
          'Video navigation back first frame: ${navigationTimer.elapsedMicroseconds}us',
        );
      }
    });
    if (settings.viewMode == 'allFolders') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final itemContext = _folderRowKeys[leftFolder]?.currentContext;
        if (itemContext == null) return;
        unawaited(
          Scrollable.ensureVisible(
            itemContext,
            alignment: 0,
            duration: const Duration(milliseconds: 120),
          ),
        );
      });
    }
  }

  void setVideoMenuOpen(bool open) {
    if (_isMenuOpen == open) return;
    setState(() => _isMenuOpen = open);
  }

  void _beginSelection(String path) {
    setState(() {
      _selectionMode = true;
      _selectedPaths.add(path);
    });
    _showMessage('Selection mode enabled');
  }

  void _toggleSelection(String path) {
    setState(() {
      if (!_selectedPaths.add(path)) _selectedPaths.remove(path);
      if (_selectedPaths.isEmpty) _selectionMode = false;
    });
  }

  void _exitSelection() {
    setState(() {
      _selectionMode = false;
      _selectedPaths.clear();
    });
  }

  Future<void> _showAnchoredMenu(List<PopupMenuEntry<String>> items) async {
    final buttonContext = _menuButtonKey.currentContext;
    if (buttonContext == null) return;
    setVideoMenuOpen(true);
    try {
      final selection = await showContentSizedMenu<String>(
        context: context,
        anchorContext: buttonContext,
        items: contentMenuItemsFromPopupEntries(items),
      );
      if (selection != null) await _handleMenuAction(selection);
    } finally {
      if (mounted) setVideoMenuOpen(false);
    }
  }

  List<PopupMenuEntry<String>> _mainMenuItems() {
    if (!_selectionMode || _selectedPaths.isEmpty) {
      return [
        const PopupMenuItem(value: 'select', child: Text('Select')),
        const PopupMenuItem(value: 'select_all', child: Text('Select All')),
        const PopupMenuItem(value: 'sort', child: Text('Sort by')),
      ];
    }
    return [
      const PopupMenuItem(value: 'select_all', child: Text('Select All')),
      const PopupMenuItem(value: 'rename', child: Text('Rename')),
      const PopupMenuItem(value: 'copy', child: Text('Copy')),
      const PopupMenuItem(value: 'cut', child: Text('Cut')),
      const PopupMenuItem(value: 'delete', child: Text('Delete')),
      const PopupMenuItem(value: 'label', child: Text('Label')),
      const PopupMenuItem(value: 'properties', child: Text('Properties')),
    ];
  }

  Future<void> _handleMenuAction(String action) async {
    switch (action) {
      case 'select':
        setState(() => _selectionMode = true);
        _showMessage('Selection mode enabled');
        return;
      case 'select_all':
        final state = ref.read(videoTabProvider(widget.sessionId));
        final settings = ref.read(videoPageSettingsProvider);
        final entries = _currentSelectableEntries(state, settings);
        final paths = <String>{
          for (final entry in entries)
            entry is VideoFile
                ? 'file:${entry.relativePath}'
                : 'folder:${(entry as VideoFolder).relativePath}',
        };
        setState(() {
          _selectedPaths
            ..clear()
            ..addAll(paths);
          _selectionMode = paths.isNotEmpty;
        });
        _showMessage('${paths.length} items selected');
        return;
      case 'sort':
        await Future<void>.delayed(Duration.zero);
        final settings = ref.read(videoPageSettingsProvider);
        await _showAnchoredMenu([
          PopupMenuItem(
            value: 'sort_picker',
            enabled: false,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: SizedBox(
              width: 320,
              child: VideoSortPicker(
                field: settings.sortField,
                ascending: settings.sortAscending,
                applyFieldImmediately: false,
                onChanged: (field, ascending) {
                  unawaited(_saveSort(field, ascending));
                  dismissContentSizedMenu();
                },
              ),
            ),
          ),
        ]);
        return;
      case 'label':
        await Future<void>.delayed(Duration.zero);
        final selectedCount = _selectedTargets().length;
        await _showAnchoredMenu([
          if (selectedCount == 1)
            const PopupMenuItem(
              value: 'status:lastPlayed',
              child: Text('Last Played'),
            ),
          const PopupMenuItem(value: 'status:newVideo', child: Text('NEW')),
          const PopupMenuItem(
            value: 'status:inProgress',
            child: Text('In Progress'),
          ),
          const PopupMenuItem(
            value: 'status:finished',
            child: Text('Finished'),
          ),
          const PopupMenuItem(value: 'status:none', child: Text('None')),
        ]);
        return;
      case 'status:lastPlayed':
      case 'status:newVideo':
      case 'status:inProgress':
      case 'status:finished':
      case 'status:none':
        await _applyStatusAction(action.substring('status:'.length));
        return;
      case 'rowStatus:lastPlayed':
      case 'rowStatus:newVideo':
      case 'rowStatus:inProgress':
      case 'rowStatus:finished':
      case 'rowStatus:none':
        final state = ref.read(videoTabProvider(widget.sessionId));
        final video = state.library?.videos
            .where(
              (item) =>
                  item.relativePath == _rowStatusVideoPath &&
                  item.driveId == state.library?.drive.id,
            )
            .firstOrNull;
        if (video != null) {
          await _applyStatusTargets([
            VideoStatusTarget(
              driveId: video.driveId,
              relativePath: video.relativePath,
            ),
          ], action.substring('rowStatus:'.length));
        } else {
          _showMessage('The selected video is no longer available');
        }
        return;
      case 'properties':
        await _showSelectedProperties();
        return;
      case 'rename':
        await _renameSelected();
        return;
      case 'delete':
        await _deleteSelected();
        return;
      case 'copy':
        _pendingCopyTargets = _selectedTargets();
        _pendingCutVideos = [];
        _pendingTargetsAreCut = false;
        _exitSelection();
        _showMessage(
          '${_pendingCopyTargets.length} item(s) ready to copy; open a folder and tap Paste',
        );
        return;
      case 'cut':
        final targets = _selectedTargets();
        final library = ref.read(videoTabProvider(widget.sessionId)).library;
        _pendingCopyTargets = targets;
        _pendingCutVideos = library == null
            ? []
            : library.videos
                  .where(
                    (video) => targets.any(
                      (target) =>
                          target.driveId == video.driveId &&
                          (target.isFolder
                              ? video.relativePath.startsWith(
                                  '${target.relativePath}/',
                                )
                              : video.relativePath == target.relativePath),
                    ),
                  )
                  .toList();
        _pendingTargetsAreCut = true;
        _exitSelection();
        _showMessage(
          '${_pendingCopyTargets.length} item(s) ready to cut; open a folder and tap Paste',
        );
        return;
    }
  }

  Future<void> _saveSort(String field, bool ascending) async {
    try {
      await ref
          .read(videoPageSettingsProvider.notifier)
          .update(
            ref
                .read(videoPageSettingsProvider)
                .copyWith(sortField: field, sortAscending: ascending),
          );
      if (mounted) _showMessage('Video sort updated');
    } catch (error) {
      if (mounted) _showMessage('Could not save Video sort: $error');
    }
  }

  List<VideoFile> _visibleVideos(VideoLibraryTabState state) {
    final settings = ref.read(videoPageSettingsProvider);
    return (state.library?.videos ?? const <VideoFile>[])
        .where((video) => _isVisibleFile(video, settings))
        .toList(growable: false);
  }

  Future<VideoFile?> _mostRecentAvailable() async {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final videos = _visibleVideos(state);
    final recentlyPlayed = await ref
        .read(videoInformationProvider)
        .recentlyPlayed(videos);
    return recentlyPlayed.isEmpty ? null : recentlyPlayed.first;
  }

  Future<void> _playRecent() async {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final VideoFile? video;
    try {
      video = await _mostRecentAvailable();
    } catch (error) {
      if (mounted) _showMessage('Could not load video history: $error');
      return;
    }
    if (!mounted) return;
    if (video == null) {
      _showMessage('No recently played video');
      return;
    }
    final selectedVideo = video;
    final root = state.library?.drive.path;
    if (root == null) return;
    final videoItems = _buildPlayerItems(
      _stableEntries?.whereType<VideoFile>().toList() ?? _visibleVideos(state),
      root,
    );
    await openVideoFile(
      context,
      ref,
      path: _absoluteVideoPath(root, selectedVideo.relativePath),
      name: selectedVideo.name,
      playlist: videoItems,
      videoLibrary: state.library,
      currentIndex: videoItems.indexWhere(
        (item) => item.videoFile?.relativePath == selectedVideo.relativePath,
      ),
      onExternalOpen: () => _recordPlaybackStarted(selectedVideo),
    );
  }

  List<Object> _currentSelectableEntries(
    VideoLibraryTabState state,
    VideoPageSettings settings,
  ) {
    final library = state.library;
    if (library == null) return const [];
    final visibleVideos = library.videos
        .where((video) => _isVisibleFile(video, settings))
        .toList();
    final videos = switch (settings.viewMode) {
      'files' => visibleVideos,
      _ =>
        visibleVideos
            .where((video) => video.parentRelativePath == state.folderPath)
            .toList(),
    };
    if (settings.viewMode == 'files') return videos;
    final visibleVideoFolders = <String>{};
    final visibleVideoParents = <String>{};
    for (final video in visibleVideos) {
      visibleVideoParents.add(video.parentRelativePath);
      var parent = video.parentRelativePath;
      while (parent.isNotEmpty) {
        visibleVideoFolders.add(parent);
        final separator = parent.lastIndexOf('/');
        parent = separator < 0 ? '' : parent.substring(0, separator);
      }
    }
    final folders = library.folders.where((folder) {
      if (!_isVisibleFolder(folder, settings)) return false;
      if (!visibleVideoFolders.contains(folder.relativePath)) {
        return false;
      }
      if (settings.viewMode == 'allFolders' && state.folderPath.isEmpty) {
        return visibleVideoParents.contains(folder.relativePath);
      }
      if (settings.viewMode == 'allFolders') return false;
      final separator = folder.relativePath.lastIndexOf('/');
      final parent = separator < 0
          ? ''
          : folder.relativePath.substring(0, separator);
      return parent == state.folderPath;
    }).toList();
    return [...folders, ...videos];
  }

  List<VideoStatusTarget> _selectedTargets() {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final targets = <VideoStatusTarget>[];
    for (final selection in _selectedPaths) {
      final separator = selection.indexOf(':');
      if (separator < 0) continue;
      targets.add(
        VideoStatusTarget(
          driveId: state.library?.drive.id ?? '',
          relativePath: selection.substring(separator + 1),
          isFolder: selection.startsWith('folder:'),
        ),
      );
    }
    return targets;
  }

  Future<void> _applyStatusAction(String statusName) async {
    await _applyStatusTargets(_selectedTargets(), statusName);
  }

  String? _rowStatusVideoPath;

  Future<void> _showRowStatusMenu(VideoFile video) async {
    _rowStatusVideoPath = video.relativePath;
    await _showAnchoredMenu([
      const PopupMenuItem(
        value: 'rowStatus:lastPlayed',
        child: Text('Last Played'),
      ),
      const PopupMenuItem(value: 'rowStatus:newVideo', child: Text('NEW')),
      const PopupMenuItem(
        value: 'rowStatus:inProgress',
        child: Text('In Progress'),
      ),
      const PopupMenuItem(value: 'rowStatus:finished', child: Text('Finished')),
      const PopupMenuItem(value: 'rowStatus:none', child: Text('None')),
    ]);
    _rowStatusVideoPath = null;
  }

  Future<void> _applyStatusTargets(
    List<VideoStatusTarget> targets,
    String statusName,
  ) async {
    final status = switch (statusName) {
      'lastPlayed' => VideoStatus.lastPlayed,
      'newVideo' => VideoStatus.newVideo,
      'inProgress' => VideoStatus.inProgress,
      'finished' => VideoStatus.finished,
      _ => VideoStatus.none,
    };
    try {
      final result = await ref
          .read(setVideoStatusProvider)
          .call(targets: targets, status: status);
      ref.read(videoStatusRefreshProvider.notifier).state++;
      if (_selectionMode) _exitSelection();
      if (result.foldersWithoutPlayedVideos.isNotEmpty) {
        _showMessage(
          'No video in ${result.foldersWithoutPlayedVideos.length} selected '
          'folder(s) has ever been played; those folders were unchanged',
        );
      } else {
        final label = switch (status) {
          VideoStatus.lastPlayed => 'Last Played',
          VideoStatus.newVideo => 'NEW',
          VideoStatus.inProgress => 'In Progress',
          VideoStatus.finished => 'Finished',
          VideoStatus.none => 'None',
        };
        _showMessage('Marked ${targets.length} item(s) as $label');
      }
    } catch (error) {
      _showMessage('Could not update video status: $error');
    }
  }

  List<VideoPlayerItem> _buildPlayerItems(
    List<VideoFile> videos,
    String rootPath, [
    Map<String, VideoIndexRecord>? records,
  ]) => [
    for (final item in videos)
      VideoPlayerItem.fromVideoFile(
        item,
        absolutePath: _absoluteVideoPath(rootPath, item.relativePath),
        knownInformation: records?[item.relativePath]?.information,
      ),
  ];

  Future<void> _recordPlaybackStarted(VideoFile video) async {
    await ref.read(videoInformationProvider).markPlayed(video);
    ref.read(videoStatusRefreshProvider.notifier).state++;
  }

  Future<void> _openVideo(
    VideoFile video,
    List<VideoPlayerItem> playlist,
  ) async {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final root = state.library?.drive.path;
    if (root == null) return;
    final path = _absoluteVideoPath(root, video.relativePath);
    var scrollPath = path;
    final opened = await openVideoFile(
      context,
      ref,
      path: path,
      name: video.name,
      playlist: playlist,
      videoLibrary: state.library,
      currentIndex: playlist.indexWhere((item) => item.path == path),
      onExternalOpen: () => _recordPlaybackStarted(video),
      onShowDetails: _showPlayerDetails,
      onRenameVideo: (item) async {
        final renamedItem = await _renameVideoFromPlayer(item);
        if (renamedItem != null) scrollPath = renamedItem.path;
        return renamedItem;
      },
      onDeleteVideo: _deleteVideoFromPlayer,
    );
    if (!opened) return;
    await _scrollVideoToTop(scrollPath);
  }

  Future<void> _showPlayerDetails(VideoPlayerItem item) async {
    final video = item.videoFile;
    if (video == null) {
      _showMessage('Video details are unavailable');
      return;
    }
    await _showPathProperties(video.driveId, video.relativePath, video: video);
  }

  Future<VideoPlayerItem?> _renameVideoFromPlayer(VideoPlayerItem item) async {
    final video = item.videoFile;
    if (video == null) {
      _showMessage('This video cannot be renamed from the player');
      return null;
    }
    final newName = await showNameEntryDialog(
      context,
      title: 'Rename',
      initialName: video.name,
    );
    if (newName == null) return null;
    if (newName.isEmpty) {
      _showMessage('Cannot rename: enter a name');
      return null;
    }
    final newRelativePath = _joinRelativePath(
      video.parentRelativePath,
      newName,
    );
    try {
      await ref
          .read(videoInformationProvider)
          .renamePath(
            driveId: video.driveId,
            relativePath: video.relativePath,
            newName: newName,
          );
    } catch (error) {
      if (mounted) _showMessage('Could not rename this video: $error');
      return null;
    }
    final oldPath = _absolutePathFor(video.driveId, video.relativePath);
    final newPath = _absolutePathFor(video.driveId, newRelativePath);
    if (oldPath != null && newPath != null) {
      FileChangeNotifier.instance.publish([
        FileChange(
          kind: FileChangeKind.renamed,
          oldPath: oldPath,
          newPath: newPath,
        ),
      ]);
    }
    final extensionIndex = newName.lastIndexOf('.');
    final renamedVideo = VideoFile(
      driveId: video.driveId,
      relativePath: newRelativePath,
      name: newName,
      extension: extensionIndex < 0
          ? ''
          : newName.substring(extensionIndex + 1).toLowerCase(),
      size: video.size,
      modified: video.modified,
      isHidden: newName.startsWith('.'),
      isInsideNomedia: video.isInsideNomedia,
    );
    if (mounted) _showMessage('Video renamed');
    return VideoPlayerItem(
      path: newPath ?? item.path,
      name: newName,
      videoFile: renamedVideo,
      knownInformation: item.knownInformation,
    );
  }

  Future<bool> _deleteVideoFromPlayer(VideoPlayerItem item) async {
    final video = item.videoFile;
    if (video == null) {
      _showMessage('This video cannot be deleted from the player');
      return false;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirm deletion'),
        content: Text('Delete "${video.name}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    try {
      await ref
          .read(videoInformationProvider)
          .deletePath(driveId: video.driveId, relativePath: video.relativePath);
      final path = _absolutePathFor(video.driveId, video.relativePath);
      if (path != null) {
        FileChangeNotifier.instance.publish([
          FileChange(kind: FileChangeKind.deleted, path: path),
        ]);
      }
      if (mounted) _showMessage('Video deleted');
      return true;
    } catch (error) {
      if (mounted) _showMessage('Could not delete this video: $error');
      return false;
    }
  }

  Future<void> _scrollVideoToTop(String path) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final targetKey = _videoRowKeys.putIfAbsent(path, GlobalKey.new);

    Future<bool> revealTarget() async {
      final itemContext = targetKey.currentContext;
      if (itemContext == null || !itemContext.mounted) return false;
      await Scrollable.ensureVisible(
        itemContext,
        alignment: 0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
      return true;
    }

    if (await revealTarget()) return;
    if (!_itemsScrollController.hasClients) return;

    final listing = _memoizedListing;
    final entries = listing?.entries ?? _stableEntries;
    final rootPath =
        listing?.library.drive.path ??
        ref.read(videoTabProvider(widget.sessionId)).library?.drive.path;
    if (entries == null || rootPath == null) return;
    final targetIndex = entries.indexWhere(
      (entry) =>
          entry is VideoFile &&
          _absoluteVideoPath(rootPath, entry.relativePath) == path,
    );
    if (targetIndex < 0) return;

    final scrollPosition = _itemsScrollController.position;
    final estimatedOffset = entries.length <= 1
        ? scrollPosition.minScrollExtent
        : scrollPosition.maxScrollExtent * targetIndex / (entries.length - 1);
    _itemsScrollController.jumpTo(
      estimatedOffset
          .clamp(scrollPosition.minScrollExtent, scrollPosition.maxScrollExtent)
          .toDouble(),
    );

    for (var attempt = 0; attempt < 8; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !_itemsScrollController.hasClients) return;
      if (await revealTarget()) return;

      final visibleEntries = <(int, double)>[];
      for (var index = 0; index < entries.length; index++) {
        final entry = entries[index];
        final key = switch (entry) {
          VideoFile() =>
            _videoRowKeys[_absoluteVideoPath(rootPath, entry.relativePath)],
          VideoFolder() => _folderRowKeys[entry.relativePath],
          _ => null,
        };
        final renderObject = key?.currentContext?.findRenderObject();
        if (renderObject is RenderBox && renderObject.hasSize) {
          visibleEntries.add((
            index,
            renderObject.localToGlobal(Offset.zero).dy,
          ));
        }
      }
      if (visibleEntries.length < 2) continue;

      final first = visibleEntries.first;
      final last = visibleEntries.last;
      final indexDelta = last.$1 - first.$1;
      final topDelta = last.$2 - first.$2;
      if (indexDelta == 0 || topDelta.abs() < 1) continue;

      final viewportContext =
          _itemsScrollController.position.context.storageContext;
      if (!viewportContext.mounted) continue;
      final viewportObject = viewportContext.findRenderObject();
      if (viewportObject is! RenderBox || !viewportObject.hasSize) continue;
      final pixelsPerEntry = topDelta / indexDelta;
      final estimatedTargetTop =
          first.$2 + (targetIndex - first.$1) * pixelsPerEntry;
      final correction =
          estimatedTargetTop - viewportObject.localToGlobal(Offset.zero).dy;
      final position = _itemsScrollController.position;
      final nextOffset = (_itemsScrollController.offset + correction)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if ((nextOffset - _itemsScrollController.offset).abs() < 1) return;
      _itemsScrollController.jumpTo(nextOffset);
    }
    await revealTarget();
  }

  Future<void> _showVideoAction(VideoFile video, String action) async {
    final selectionKey = 'file:${video.relativePath}';
    switch (action) {
      case 'properties':
        await _showPathProperties(
          video.driveId,
          video.relativePath,
          video: video,
        );
      case 'rename':
        setState(() {
          _selectedPaths
            ..clear()
            ..add(selectionKey);
          _selectionMode = true;
        });
        await _renameSelected();
      case 'delete':
        setState(() {
          _selectedPaths
            ..clear()
            ..add(selectionKey);
          _selectionMode = true;
        });
        await _deleteSelected();
      case 'label':
        await _showRowStatusMenu(video);
    }
  }

  Future<void> _showSelectedProperties() async {
    final targets = _selectedTargets();
    if (targets.isEmpty) {
      _showMessage('No selected items are available for properties');
      return;
    }
    for (final target in targets) {
      final video = target.isFolder
          ? null
          : ref
                .read(videoTabProvider(widget.sessionId))
                .library
                ?.videos
                .where((item) => item.relativePath == target.relativePath)
                .firstOrNull;
      await _showPathProperties(
        target.driveId,
        target.relativePath,
        video: video,
      );
      if (!mounted) return;
    }
  }

  Future<void> _showPathProperties(
    String driveId,
    String relativePath, {
    VideoFile? video,
  }) async {
    try {
      final repository = ref.read(videoInformationProvider);
      final values = await Future.wait([
        repository.getPathProperties(
          driveId: driveId,
          relativePath: relativePath,
        ),
        if (video != null) repository.getInformation(video),
      ]);
      if (!mounted) return;
      final properties = values.first as VideoPathProperties;
      final record = video == null ? null : values[1] as VideoIndexRecord?;
      final information = record?.information;
      final root = ref
          .read(videoTabProvider(widget.sessionId))
          .library
          ?.drive
          .name;
      final details = <String>[
        'Name: ${relativePath.split('/').last}',
        'Path: ${root ?? 'Storage'}/$relativePath',
        'Files: ${properties.fileCount}',
        'Folders: ${properties.folderCount}',
        'Total size: ${formatBytes(properties.totalBytes)}',
        if (properties.modified != null)
          'Modified: ${_playedTimeLabel(properties.modified!, ref.read(appSettingsProvider).use24HourTime)}',
        if (information?.durationMilliseconds != null)
          'Duration: ${_formatDuration(information!.durationMilliseconds)}',
        if (information?.resolutionLabel != null)
          'Resolution: ${information!.resolutionLabel}',
        if (information?.frameRate != null)
          'Frame rate: ${_formatFrameRate(information!.frameRate!)} fps',
        if (record != null) 'Status: ${record.status.storageValue}',
        if (record?.playedAt != null)
          'Played: ${_playedTimeLabel(record!.playedAt!, ref.read(appSettingsProvider).use24HourTime)}',
      ];
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Properties'),
          content: SingleChildScrollView(child: Text(details.join('\n'))),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      if (mounted) _showMessage('Properties shown');
    } catch (error) {
      if (mounted) _showMessage('Could not read properties: $error');
    }
  }

  Future<void> _renameSelected() async {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final library = state.library;
    final targets = _selectedTargets();
    if (library == null || targets.isEmpty) {
      _showMessage('Rename is not available: no items are selected');
      return;
    }
    for (final target in targets.where((target) => target.isFolder)) {
      if (!await _confirmFolderAction(target, 'rename')) return;
    }
    if (!mounted) return;
    final input = await showNameEntryDialog(
      context,
      title: targets.length == 1 ? 'Rename' : 'Batch rename',
      extensionNote: targets.length == 1
          ? ''
          : 'The selected items will be named with an increasing number.',
      initialName: targets.length == 1
          ? targets.single.relativePath.split('/').last
          : '',
    );
    if (input == null) {
      _showMessage('Rename cancelled');
      return;
    }
    if (input.isEmpty) {
      _showMessage('Cannot rename: enter a name');
      return;
    }
    if (!mounted) return;
    var renamed = 0;
    Object? failure;
    final changes = <FileChange>[];
    for (var index = 0; index < targets.length; index++) {
      final target = targets[index];
      final sourceName = target.relativePath.split('/').last;
      final extension = target.isFolder || !sourceName.contains('.')
          ? ''
          : '.${sourceName.substring(sourceName.lastIndexOf('.') + 1)}';
      final newName = targets.length == 1
          ? input
          : '$input (${index + 1})$extension';
      try {
        await ref
            .read(videoInformationProvider)
            .renamePath(
              driveId: target.driveId,
              relativePath: target.relativePath,
              newName: newName,
            );
        renamed++;
        final oldPath = _absolutePathFor(target.driveId, target.relativePath);
        final newPath = _absolutePathFor(
          target.driveId,
          _joinRelativePath(
            target.relativePath.contains('/')
                ? target.relativePath.substring(
                    0,
                    target.relativePath.lastIndexOf('/'),
                  )
                : '',
            newName,
          ),
        );
        if (oldPath != null && newPath != null) {
          changes.add(
            FileChange(
              kind: FileChangeKind.renamed,
              oldPath: oldPath,
              newPath: newPath,
            ),
          );
        }
      } catch (error) {
        failure ??= error;
      }
    }
    FileChangeNotifier.instance.publish(changes);
    _exitSelection();
    _showMessage(
      renamed > 0
          ? '$renamed item(s) renamed${failure == null ? '' : '; some could not be renamed: $failure'}'
          : 'Rename failed: $failure',
    );
  }

  Future<bool> _confirmFolderAction(
    VideoStatusTarget folder,
    String action,
  ) async {
    try {
      final properties = await ref
          .read(videoInformationProvider)
          .getPathProperties(
            driveId: folder.driveId,
            relativePath: folder.relativePath,
          );
      if (!mounted) return false;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            '${action[0].toUpperCase()}${action.substring(1)} folder',
          ),
          content: Text(
            'This $action affects the entire folder, including hidden and '
            'non-video items that are not shown on this page. It contains '
            '${properties.folderCount} folders, ${properties.fileCount} files, '
            'including ${properties.otherItemCount} non-video items.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(action[0].toUpperCase() + action.substring(1)),
            ),
          ],
        ),
      );
      if (confirmed != true) {
        _showMessage(
          '${action[0].toUpperCase()}${action.substring(1)} cancelled',
        );
        return false;
      }
      return true;
    } catch (error) {
      if (mounted) _showMessage('Could not inspect folder: $error');
      return false;
    }
  }

  Future<void> _deleteSelected() async {
    final targets = _selectedTargets();
    if (targets.isEmpty) {
      _showMessage('Delete is not available: no items are selected');
      return;
    }
    for (final target in targets.where((target) => target.isFolder)) {
      if (!await _confirmFolderAction(target, 'delete')) return;
    }
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Confirm deletion'),
        content: Text('Delete ${targets.length} selected item(s)?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      _showMessage('Delete cancelled');
      return;
    }
    var deleted = 0;
    Object? failure;
    final changes = <FileChange>[];
    for (final target in targets) {
      try {
        await ref
            .read(videoInformationProvider)
            .deletePath(
              driveId: target.driveId,
              relativePath: target.relativePath,
            );
        deleted++;
        final path = _absolutePathFor(target.driveId, target.relativePath);
        if (path != null) {
          changes.add(FileChange(kind: FileChangeKind.deleted, path: path));
        }
      } catch (error) {
        failure ??= error;
      }
    }
    FileChangeNotifier.instance.publish(changes);
    _exitSelection();
    _showMessage(
      deleted > 0
          ? '$deleted item(s) deleted${failure == null ? '' : '; some failed: $failure'}'
          : 'Delete failed: $failure',
    );
  }

  Future<void> _pastePending() async {
    final state = ref.read(videoTabProvider(widget.sessionId));
    final library = state.library;
    if (library == null) {
      _showMessage('Cannot paste: the video library is unavailable');
      return;
    }
    if (state.folderPath.isEmpty) {
      _showMessage('Open a folder first to choose a paste destination');
      return;
    }
    final isCut = _pendingTargetsAreCut;
    var copied = 0;
    var moved = 0;
    Object? failure;
    String? applyToAll;
    final changes = <FileChange>[];
    for (final source in List<VideoStatusTarget>.of(_pendingCopyTargets)) {
      final sourceName = source.relativePath.split('/').last;
      final targetRelativePath = '${state.folderPath}/$sourceName';
      if (isCut &&
          source.driveId == library.drive.id &&
          source.relativePath == targetRelativePath) {
        failure ??= StateError('The selected item is already in this folder');
        continue;
      }
      var targetName = sourceName;
      var replace = false;
      try {
        final exists = await ref
            .read(videoInformationProvider)
            .pathExists(
              driveId: library.drive.id,
              relativePath: targetRelativePath,
            );
        if (exists) {
          final decision = applyToAll ?? await _showPasteConflict(sourceName);
          if (decision == null || decision == 'cancel') break;
          if (decision == 'skip' || decision == 'skipAll') continue;
          if (decision == 'replaceAll' ||
              decision == 'renameAll' ||
              decision == 'skipAll') {
            applyToAll = decision;
          }
          if (decision == 'rename' || decision == 'renameAll') {
            final newName = await _promptPasteName(sourceName);
            if (newName == null || newName.isEmpty) continue;
            targetName = newName;
          } else {
            replace = decision == 'replace' || decision == 'replaceAll';
          }
        }
        final action = isCut ? 'move' : 'copy';
        if (source.isFolder && !await _confirmFolderAction(source, action)) {
          continue;
        }
        await ref
            .read(videoInformationProvider)
            .copyPath(
              sourceDriveId: source.driveId,
              sourceRelativePath: source.relativePath,
              destinationDriveId: library.drive.id,
              destinationRelativePath: state.folderPath,
              targetName: targetName,
              replaceExisting: replace,
            );
        final destinationRelativePath = _joinRelativePath(
          state.folderPath,
          targetName,
        );
        if (isCut) {
          try {
            await ref
                .read(videoInformationProvider)
                .deletePath(
                  driveId: source.driveId,
                  relativePath: source.relativePath,
                );
          } catch (error) {
            failure ??= error;
            final destinationPath = _absolutePathFor(
              library.drive.id,
              destinationRelativePath,
            );
            if (destinationPath != null) {
              changes.add(
                FileChange(kind: FileChangeKind.created, path: destinationPath),
              );
            }
            continue;
          }
          moved++;
          final sourcePath = _absolutePathFor(
            source.driveId,
            source.relativePath,
          );
          final destinationPath = _absolutePathFor(
            library.drive.id,
            destinationRelativePath,
          );
          if (sourcePath != null && destinationPath != null) {
            changes.add(
              FileChange(
                kind: FileChangeKind.renamed,
                oldPath: sourcePath,
                newPath: destinationPath,
              ),
            );
          } else {
            if (sourcePath != null) {
              changes.add(
                FileChange(kind: FileChangeKind.deleted, path: sourcePath),
              );
            }
            if (destinationPath != null) {
              changes.add(
                FileChange(kind: FileChangeKind.created, path: destinationPath),
              );
            }
          }
          if (source.driveId != library.drive.id) {
            for (final video in _pendingCutVideos.where(
              (video) =>
                  video.driveId == source.driveId &&
                  (source.isFolder
                      ? video.relativePath.startsWith('${source.relativePath}/')
                      : video.relativePath == source.relativePath),
            )) {
              final suffix = video.relativePath == source.relativePath
                  ? ''
                  : video.relativePath.substring(
                      source.relativePath.length + 1,
                    );
              final movedPath = suffix.isEmpty
                  ? destinationRelativePath
                  : '$destinationRelativePath/$suffix';
              final name = movedPath.split('/').last;
              await ref
                  .read(videoInformationProvider)
                  .moveRecord(
                    video,
                    VideoFile(
                      driveId: library.drive.id,
                      relativePath: movedPath,
                      name: name,
                      extension: video.extension,
                      size: video.size,
                      modified: video.modified,
                      isHidden: movedPath
                          .split('/')
                          .any((part) => part.startsWith('.')),
                      isInsideNomedia: video.isInsideNomedia,
                    ),
                  );
            }
          }
        } else {
          copied++;
          final path = _absolutePathFor(
            library.drive.id,
            destinationRelativePath,
          );
          if (path != null) {
            changes.add(
              FileChange(
                kind: replace
                    ? FileChangeKind.modified
                    : FileChangeKind.created,
                path: path,
              ),
            );
          }
        }
      } catch (error) {
        failure ??= error;
      }
    }
    if (!mounted) return;
    FileChangeNotifier.instance.publish(changes);
    setState(() {
      _pendingCopyTargets = [];
      _pendingCutVideos = [];
      _pendingTargetsAreCut = false;
    });
    _showMessage(
      (isCut ? moved : copied) > 0
          ? '${isCut ? moved : copied} item(s) ${isCut ? 'moved' : 'pasted'}${failure == null ? '' : '; some failed: $failure'}'
          : failure == null
          ? 'Paste cancelled or no items were ${isCut ? 'moved' : 'copied'}'
          : '${isCut ? 'Move' : 'Paste'} failed: $failure',
    );
  }

  String? _absolutePathFor(String driveId, String relativePath) {
    final currentDrive = ref
        .read(videoTabProvider(widget.sessionId))
        .library
        ?.drive;
    final drivePath = currentDrive?.id == driveId
        ? currentDrive!.path
        : (ref.read(availableStorageDevicesProvider).asData?.value ?? const [])
              .where((device) => device.id == driveId)
              .firstOrNull
              ?.path;
    if (drivePath == null) return null;
    final relative = relativePath.replaceAll('/', Platform.pathSeparator);
    return relative.isEmpty
        ? drivePath
        : '$drivePath${Platform.pathSeparator}$relative';
  }

  void _queueFileChanges(FileChangeEvent event) {
    if (!mounted) return;
    _pendingFileChanges.addAll(event.changes);
    if (_applyingFileChanges) return;
    unawaited(_drainVideoFileChanges());
  }

  Future<void> _drainVideoFileChanges() async {
    _applyingFileChanges = true;
    try {
      while (mounted && _pendingFileChanges.isNotEmpty) {
        final changes = List<FileChange>.of(_pendingFileChanges);
        _pendingFileChanges.clear();
        try {
          await ref
              .read(videoTabProvider(widget.sessionId).notifier)
              .applyFileChanges(
                FileChangeEvent(changes),
                settings: ref.read(videoPageSettingsProvider),
              );
        } catch (error) {
          if (mounted) {
            _showMessage('Could not sync changed video files: $error');
          }
        }
      }
    } finally {
      _applyingFileChanges = false;
      if (mounted && _pendingFileChanges.isNotEmpty) {
        unawaited(_drainVideoFileChanges());
      }
    }
  }

  String _joinRelativePath(String parent, String name) =>
      parent.isEmpty ? name : '$parent/$name';

  Future<String?> _showPasteConflict(String name) => showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Item already exists'),
      content: Text('"$name" already exists in this folder.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'cancel'),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'skipAll'),
          child: const Text('Skip all'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'skip'),
          child: const Text('Skip'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'renameAll'),
          child: const Text('Rename all'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'rename'),
          child: const Text('Rename'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'replace'),
          child: const Text('Replace'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, 'replaceAll'),
          child: const Text('Replace all'),
        ),
      ],
    ),
  );

  Future<String?> _promptPasteName(String currentName) async {
    return showNameEntryDialog(
      context,
      title: 'Rename copied item',
      initialName: currentName,
    );
  }

  Future<void> _showPlayHint() async {
    try {
      final video = await _mostRecentAvailable();
      if (!mounted) return;
      _showMessage(
        video?.name ?? 'No recently played video',
        duration: const Duration(seconds: 2),
      );
    } catch (error) {
      if (mounted) _showMessage('Could not load video history: $error');
    }
  }

  void _showMessage(String message, {Duration? duration}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: duration ?? const Duration(seconds: 2),
        ),
      );
  }

  Widget _playlistMenuButton(
    List<VideoPlaylist> playlists, {
    bool loading = false,
    Object? error,
  }) => ContentSizedMenuButton<String>(
    builder: (context, openMenu) => IconButton(
      tooltip: 'Playlists',
      onPressed: openMenu,
      icon: const Icon(Icons.queue_music),
    ),
    onSelected: (action) => unawaited(_handlePlaylistMenuAction(action)),
    itemBuilder: (context) {
      final expandedPlaylistOptions = <String>{};
      return [
        if (loading)
          const PopupMenuItem(
            enabled: false,
            child: Text('Loading playlists…'),
          ),
        if (error != null)
          PopupMenuItem(
            enabled: false,
            child: Text('Could not load playlists: $error'),
          ),
        for (final playlist in playlists)
          PopupMenuItem(
            value: 'open|${playlist.id}',
            child: playlist.isTemporary
                ? Row(
                    children: [
                      Expanded(
                        child: FutureBuilder<String>(
                          future: _playlistSummaryFutures.putIfAbsent(
                            playlist.id,
                            () => _playlistSummary(playlist),
                          ),
                          builder: (context, snapshot) =>
                              _buildPlaylistMenuLabel(
                                context,
                                playlist,
                                snapshot,
                              ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Save playlist',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => unawaited(
                          _handlePlaylistMenuAction('save|${playlist.id}'),
                        ),
                        icon: const Icon(Icons.save_outlined, size: 20),
                      ),
                      IconButton(
                        tooltip: 'Remove temporary playlist',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => unawaited(
                          _handlePlaylistMenuAction('remove|${playlist.id}'),
                        ),
                        icon: const Icon(Icons.close, size: 20),
                      ),
                    ],
                  )
                : StatefulBuilder(
                    builder: (context, setMenuState) {
                      final optionsExpanded = expandedPlaylistOptions.contains(
                        playlist.id,
                      );
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: FutureBuilder<String>(
                                  future: _playlistSummaryFutures.putIfAbsent(
                                    playlist.id,
                                    () => _playlistSummary(playlist),
                                  ),
                                  builder: (context, snapshot) =>
                                      _buildPlaylistMenuLabel(
                                        context,
                                        playlist,
                                        snapshot,
                                      ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Playlist options',
                                visualDensity: VisualDensity.compact,
                                onPressed: () => setMenuState(() {
                                  if (optionsExpanded) {
                                    expandedPlaylistOptions.remove(playlist.id);
                                  } else {
                                    expandedPlaylistOptions.add(playlist.id);
                                  }
                                }),
                                icon: const Icon(Icons.more_vert, size: 20),
                              ),
                            ],
                          ),
                          if (optionsExpanded)
                            Wrap(
                              alignment: WrapAlignment.end,
                              children: [
                                TextButton(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  onPressed: () {
                                    dismissContentSizedMenu();
                                    unawaited(
                                      _handlePlaylistMenuAction(
                                        'rename|${playlist.id}',
                                      ),
                                    );
                                  },
                                  child: const Text('Rename'),
                                ),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  onPressed: () {
                                    dismissContentSizedMenu();
                                    unawaited(
                                      _handlePlaylistMenuAction(
                                        'delete|${playlist.id}',
                                      ),
                                    );
                                  },
                                  child: const Text('Delete'),
                                ),
                              ],
                            ),
                        ],
                      );
                    },
                  ),
          ),
        const PopupMenuItem(
          value: 'new',
          child: Row(
            children: [
              Icon(Icons.add),
              SizedBox(width: 8),
              Text('New playlist'),
            ],
          ),
        ),
      ];
    },
  );

  Widget _buildPlaylistMenuLabel(
    BuildContext context,
    VideoPlaylist playlist,
    AsyncSnapshot<String> snapshot,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        playlist.isTemporary ? '${playlist.name} (Temporary)' : playlist.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      Text(
        snapshot.hasError
            ? 'Duration unavailable'
            : snapshot.data ?? 'Loading duration…',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );

  Future<String> _playlistSummary(VideoPlaylist playlist) async {
    final drives = await ref
        .read(storageRepositoryProvider)
        .listStorageDevices(includeUsage: false);
    final extensions = ref
        .read(fileTypeCategoriesProvider)
        .where((category) => category.name == 'Video')
        .expand((category) => category.extensions)
        .toSet();
    final durations = await Future.wait(
      playlist.videos.map((entry) async {
        final drive = drives
            .where((item) => item.id == entry.driveId)
            .firstOrNull;
        if (drive == null) return null;
        final path = _absoluteVideoPath(drive.path, entry.relativePath);
        final video = await ref.read(resolveVideoFileProvider)(
          path: path,
          extensions: extensions,
        );
        return video == null
            ? null
            : (await ref
                      .read(videoInformationProvider)
                      .getCachedInformation(video))
                  ?.information
                  ?.durationMilliseconds;
      }),
    );
    final durationText = durations.any((duration) => duration == null)
        ? '—'
        : _formatPlaylistDuration(
            durations.fold<int>(0, (total, duration) => total + duration!),
          );
    return '${playlist.videos.length} videos · $durationText';
  }

  String _formatPlaylistDuration(int milliseconds) {
    final duration = Duration(milliseconds: milliseconds);
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    return hours > 0
        ? '$hours:${minutes.toString().padLeft(2, '0')}:'
              '${seconds.toString().padLeft(2, '0')}'
        : '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Future<void> _handlePlaylistMenuAction(String action) async {
    final separator = action.indexOf('|');
    final command = separator < 0 ? action : action.substring(0, separator);
    final id = separator < 0 ? null : action.substring(separator + 1);
    final repository = ref.read(videoPlaylistRepositoryProvider);
    try {
      if (command == 'new') {
        final name = await showNameEntryDialog(context, title: 'New playlist');
        if (!mounted || name == null) return;
        final playlist = await repository.create(name: name, videos: const []);
        ref.invalidate(videoPlaylistsProvider);
        setState(() => _openedPlaylist = playlist);
        return;
      }
      if (id == null) return;
      final playlists = await repository.list();
      if (!mounted) return;
      final playlist = playlists.where((item) => item.id == id).firstOrNull;
      if (playlist == null) {
        _showMessage('This playlist is no longer available');
        ref.invalidate(videoPlaylistsProvider);
        return;
      }
      switch (command) {
        case 'open':
          setState(() => _openedPlaylist = playlist);
          return;
        case 'save':
          final name = await showNameEntryDialog(
            context,
            title: 'Save playlist',
            initialName: playlist.name,
          );
          if (!mounted || name == null) return;
          await repository.save(
            playlist.copyWith(name: name, isTemporary: false),
          );
          final saved = (await repository.list()).firstWhere(
            (item) => item.id == playlist.id,
          );
          if (_openedPlaylist?.id == playlist.id) {
            setState(() => _openedPlaylist = saved);
          }
          _playlistSummaryFutures.remove(playlist.id);
          ref.invalidate(videoPlaylistsProvider);
          _showMessage('Playlist saved');
          return;
        case 'remove':
          final remove = await _confirmPlaylistRemoval(
            playlist.name,
            action: 'Remove',
          );
          if (remove != true || !mounted) return;
          await repository.remove(playlist.id);
          if (_openedPlaylist?.id == playlist.id) {
            setState(() => _openedPlaylist = null);
          }
          ref.invalidate(videoPlaylistsProvider);
          return;
        case 'rename':
          final name = await showNameEntryDialog(
            context,
            title: 'Rename playlist',
            initialName: playlist.name,
          );
          if (!mounted || name == null) return;
          final renamed = await repository.rename(playlist.id, name);
          if (_openedPlaylist?.id == id) {
            setState(() => _openedPlaylist = renamed);
          }
          _playlistSummaryFutures.remove(id);
          ref.invalidate(videoPlaylistsProvider);
          return;
        case 'delete':
          final delete = await _confirmPlaylistRemoval(
            playlist.name,
            action: 'Delete',
          );
          if (delete != true || !mounted) return;
          await repository.remove(playlist.id);
          if (_openedPlaylist?.id == playlist.id) {
            setState(() => _openedPlaylist = null);
          }
          _playlistSummaryFutures.remove(id);
          ref.invalidate(videoPlaylistsProvider);
          return;
      }
    } catch (error) {
      if (mounted) _showMessage('Could not update playlist: $error');
    }
  }

  Future<bool?> _confirmPlaylistRemoval(
    String name, {
    required String action,
  }) => showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('$action playlist?'),
      content: Text('$action "$name"?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: Text(action),
        ),
      ],
    ),
  );

  Future<void> _persistOpenedPlaylist(List<VideoPlaylistEntry> entries) async {
    final playlist = _openedPlaylist;
    if (playlist == null) return;
    final hasCurrent = entries.any(
      (entry) =>
          entry.driveId == playlist.currentDriveId &&
          entry.relativePath == playlist.currentRelativePath,
    );
    final updated = playlist.copyWith(
      videos: entries,
      currentDriveId: hasCurrent
          ? playlist.currentDriveId
          : entries.firstOrNull?.driveId,
      currentRelativePath: hasCurrent
          ? playlist.currentRelativePath
          : entries.firstOrNull?.relativePath,
      clearCurrentVideo: entries.isEmpty,
      positionMilliseconds: hasCurrent ? playlist.positionMilliseconds : 0,
    );
    try {
      await ref.read(videoPlaylistRepositoryProvider).save(updated);
      if (!mounted) return;
      setState(() => _openedPlaylist = updated);
      _playlistSummaryFutures.remove(playlist.id);
      ref.invalidate(videoPlaylistsProvider);
    } catch (error) {
      if (mounted) _showMessage('Could not update playlist: $error');
    }
  }

  Future<void> _playOpenedPlaylist(
    VideoPlaylist playlist,
    List<VideoPlayerItem> items,
    int index,
    bool resumePlaylistPosition,
  ) async {
    if (index < 0 || index >= items.length) return;
    final current = items[index];
    await openVideoFile(
      context,
      ref,
      path: current.path,
      name: current.name,
      playlist: items,
      videoLibrary: ref.read(videoTabProvider(widget.sessionId)).library,
      currentIndex: index,
      savedPlaylist: playlist,
      resumePlaylistPosition: resumePlaylistPosition,
      forceBuiltInPlayer: true,
      onShowDetails: _showPlayerDetails,
      onRenameVideo: _renameVideoFromPlayer,
      onDeleteVideo: _deleteVideoFromPlayer,
    );
    if (!mounted) return;
    final playlists = await ref.read(videoPlaylistRepositoryProvider).list();
    setState(() {
      _openedPlaylist = playlists
          .where((item) => item.id == playlist.id)
          .firstOrNull;
    });
    ref.invalidate(videoPlaylistsProvider);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final settings = ref.watch(videoPageSettingsProvider);
    const iconSize = 24.0;
    final appBarHeight = (kToolbarHeight * 0.8)
        .clamp(40, kToolbarHeight)
        .toDouble();
    final state = ref.watch(videoTabProvider(widget.sessionId));
    final playlistState = ref.watch(videoPlaylistsProvider);
    final playlists =
        List<VideoPlaylist>.of(
          playlistState.valueOrNull ?? const <VideoPlaylist>[],
        )..sort((left, right) {
          if (left.isTemporary != right.isTemporary) {
            return left.isTemporary ? 1 : -1;
          }
          return compareStorageNames(left.name, right.name);
        });
    ref.listen<AsyncValue<List<VideoPlaylist>>>(videoPlaylistsProvider, (
      previous,
      next,
    ) {
      _playlistSummaryFutures.clear();
      final opened = _openedPlaylist;
      final updatedPlaylists = next.valueOrNull;
      if (opened == null || updatedPlaylists == null) return;
      final updated = updatedPlaylists
          .where((playlist) => playlist.id == opened.id)
          .firstOrNull;
      final unchanged =
          updated != null &&
          opened.name == updated.name &&
          opened.isTemporary == updated.isTemporary &&
          opened.currentDriveId == updated.currentDriveId &&
          opened.currentRelativePath == updated.currentRelativePath &&
          opened.positionMilliseconds == updated.positionMilliseconds &&
          opened.videos.length == updated.videos.length &&
          List.generate(opened.videos.length, (index) => index).every(
            (index) => opened.videos[index].key == updated.videos[index].key,
          );
      if (unchanged) return;
      setState(() => _openedPlaylist = updated);
    });
    ref.listen<int>(videoStatusRefreshProvider, (_, _) {
      _playlistSummaryFutures.clear();
    });
    final indexing = ref.watch(videoIndexingProvider(widget.sessionId));
    final selectableEntries = _selectionMode
        ? _currentSelectableEntries(state, settings)
        : const <Object>[];
    final selectedCount = selectableEntries
        .where(
          (entry) => _selectedPaths.contains(
            entry is VideoFile
                ? 'file:${entry.relativePath}'
                : 'folder:${(entry as VideoFolder).relativePath}',
          ),
        )
        .length;
    final statusRecords =
        ref.watch(videoStatusRecordsProvider(widget.sessionId)).valueOrNull ??
        const <String, VideoIndexRecord>{};
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final controller = ref.read(
        videoIndexingProvider(widget.sessionId).notifier,
      );
      if (state.library == null ||
          !videoSortNeedsInformation(settings.sortField)) {
        controller.stop();
      } else {
        controller.start(state.library!.videos);
      }
    });
    ref.listen<VideoPageSettings>(videoPageSettingsProvider, (previous, next) {
      if (previous?.viewMode != next.viewMode) {
        ref.read(videoTabProvider(widget.sessionId).notifier).returnToRoot();
      }
      if (previous?.showHiddenFilesAndFolders !=
              next.showHiddenFilesAndFolders ||
          previous?.recognizeNomedia != next.recognizeNomedia) {
        ref
            .read(videoTabProvider(widget.sessionId).notifier)
            .reconcileVisibility(next);
      }
    });
    ref.listen<int>(videoPlayerSettingsRequestProvider, (previous, next) {
      if (next != 0 && previous != next) _handlePlayerSettingsRequest();
    });
    if (ref.read(videoPlayerSettingsRequestProvider) != 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(videoPlayerSettingsRequestProvider) != 0) {
          _handlePlayerSettingsRequest();
        }
      });
    }
    ref.listen<AppSettings>(appSettingsProvider, (previous, next) {
      final currentState = ref.read(videoTabProvider(widget.sessionId));
      if (previous?.hideAndroidFoldersInCategoryPages !=
              next.hideAndroidFoldersInCategoryPages &&
          next.hideAndroidFoldersInCategoryPages &&
          SharedStorageScanScope.isInsideAndroidFolder(
            currentState.folderPath,
          )) {
        ref.read(videoTabProvider(widget.sessionId).notifier).returnToRoot();
      }
      if (previous?.hideAndroidFoldersInCategoryPages !=
              next.hideAndroidFoldersInCategoryPages ||
          previous?.blacklistedPaths != next.blacklistedPaths ||
          previous?.whitelistedPaths != next.whitelistedPaths) {
        if (mounted) setState(() {});
      }
    });

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: PreferredSize(
        preferredSize: Size.fromHeight(appBarHeight),
        child: Material(
          color: Theme.of(context).colorScheme.surface,
          child: SizedBox(
            height: appBarHeight,
            child: Row(
              children: [
                _compactIconButton(
                  tooltip: _selectionMode
                      ? 'Exit selection mode'
                      : _showVideoSettings || _openedPlaylist != null
                      ? 'Back to Videos'
                      : 'Open settings',
                  icon:
                      _selectionMode ||
                          _showVideoSettings ||
                          _openedPlaylist != null
                      ? Icons.arrow_back
                      : Icons.menu,
                  iconSize: iconSize,
                  onPressed: _selectionMode
                      ? _exitSelection
                      : _showVideoSettings
                      ? () => setState(() => _showVideoSettings = false)
                      : _openedPlaylist != null
                      ? () => setState(() => _openedPlaylist = null)
                      : () => ref.read(settingsPanelProvider.notifier).toggle(),
                ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null &&
                    settings.viewMode != 'files' &&
                    state.pathSegments.isNotEmpty)
                  _compactIconButton(
                    tooltip: 'Go up one folder',
                    icon: Icons.arrow_back,
                    iconSize: iconSize,
                    onPressed: _navigateUp,
                  ),
                Expanded(
                  child: _selectionMode
                      ? Text(
                          '$selectedCount/${selectableEntries.length} selected',
                          style: const TextStyle(fontSize: 19),
                        )
                      : _showVideoSettings
                      ? const Text(
                          'Video settings',
                          style: TextStyle(fontSize: 19),
                        )
                      : _openedPlaylist != null
                      ? Text(
                          _openedPlaylist!.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 19),
                        )
                      : _buildTitle(context, state),
                ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null)
                  _compactIconButton(
                    tooltip: 'Play',
                    icon: Icons.play_arrow,
                    iconSize: iconSize,
                    onPressed: _playRecent,
                    onLongPress: () => unawaited(_showPlayHint()),
                  ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null)
                  _playlistMenuButton(
                    playlists,
                    loading: playlistState.isLoading,
                    error: playlistState.error,
                  ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null)
                  _compactIconButton(
                    tooltip: 'Refresh',
                    icon: Icons.refresh,
                    iconSize: iconSize,
                    onPressed: state.isLoading ? null : _refresh,
                  ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null)
                  _compactIconButton(
                    tooltip: 'Search videos',
                    icon: Icons.search,
                    iconSize: iconSize,
                    onPressed: () {
                      final scope = _searchScope(state);
                      if (scope == null) return;
                      ref
                          .read(fileSearchProvider(widget.sessionId).notifier)
                          .open(
                            scope,
                            onResultSelected: _onSearchResultSelected,
                          );
                    },
                  ),
                if (!_selectionMode &&
                    !_showVideoSettings &&
                    _openedPlaylist == null)
                  _compactIconButton(
                    tooltip: 'Video page settings',
                    icon: Icons.tune,
                    iconSize: iconSize,
                    onPressed: () => setState(() => _showVideoSettings = true),
                  ),
                if (!_showVideoSettings && _openedPlaylist == null)
                  _compactIconButton(
                    key: _menuButtonKey,
                    tooltip: 'More options',
                    onPressed: () => _showAnchoredMenu(_mainMenuItems()),
                    icon: Icons.more_vert,
                    iconSize: iconSize,
                  ),
              ],
            ),
          ),
        ),
      ),
      body: _showVideoSettings
          ? VideoSettingsPage(openPlayerSection: _openPlayerSettingsRequested)
          : _openedPlaylist == null
          ? _buildBody(context, state, settings, indexing, statusRecords)
          : VideoPlaylistContentPage(
              key: ValueKey(_openedPlaylist!.id),
              playlist: _openedPlaylist!,
              library: state.library,
              settings: settings,
              appSettings: ref.watch(appSettingsProvider),
              onChanged: (entries) =>
                  unawaited(_persistOpenedPlaylist(entries)),
              onPlay: (items, index, resumePosition) => _playOpenedPlaylist(
                _openedPlaylist!,
                items,
                index,
                resumePosition,
              ),
            ),
      bottomNavigationBar: _buildBottomBar(context, state, settings),
    );
  }

  Widget? _buildBottomBar(
    BuildContext context,
    VideoLibraryTabState state,
    VideoPageSettings settings,
  ) {
    if (_showVideoSettings || _openedPlaylist != null) return null;
    final showPathBar =
        settings.showPathBar &&
        !_selectionMode &&
        state.pathSegments.isNotEmpty;
    if (_pendingCopyTargets.isEmpty && !showPathBar) return null;
    final color = Theme.of(context).colorScheme.surfaceContainer;
    return Material(
      color: color,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_pendingCopyTargets.isNotEmpty)
            SafeArea(
              bottom: !showPathBar,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${_pendingCopyTargets.length} item(s) ready to ${_pendingTargetsAreCut ? 'move' : 'copy'}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: _pastePending,
                      child: const Text('Paste'),
                    ),
                    TextButton(
                      onPressed: () {
                        setState(() {
                          _pendingCopyTargets = [];
                          _pendingCutVideos = [];
                          _pendingTargetsAreCut = false;
                        });
                      },
                      child: const Text('Cancel'),
                    ),
                  ],
                ),
              ),
            ),
          if (showPathBar)
            SafeArea(
              top: false,
              child: SizedBox(
                height: _folderRowHeight(context, settings) * 0.48,
                width: double.infinity,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: MarqueeText(
                      _videoPath(
                        state.library?.drive.name ?? 'Internal Storage',
                        state.folderPath,
                      ),
                      style: const TextStyle(fontSize: 14),
                      styleMode: MarqueeStyle.pauseAndLoop,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  double _folderRowHeight(BuildContext context, VideoPageSettings settings) {
    final theme = Theme.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final width = (MediaQuery.sizeOf(context).width - 120)
        .clamp(120, 900)
        .toDouble();
    double measure(String text, TextStyle? style, {int? maxLines}) {
      if (style == null) return 0;
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: Directionality.of(context),
        textScaler: scaler,
        maxLines: maxLines,
      )..layout(maxWidth: width);
      return painter.height;
    }

    final titleHeight = measure('Folder name', _videoNameStyle(theme));
    final details = [
      if (settings.showContents) '999 folders - 999 videos',
      if (settings.showSize) '999.9 GB',
      if (settings.showDate) '2026-10-19',
    ].join(' · ');
    final detailsHeight = details.isEmpty
        ? 0.0
        : measure(details, _detailStyle(theme));
    final pathHeight = settings.showPath
        ? measure('Storage drive/folder path', _pathStyle(theme), maxLines: 1)
        : 0.0;
    final contentHeight =
        titleHeight +
        detailsHeight +
        pathHeight +
        (details.isNotEmpty ? 2 : 0) +
        (settings.showPath ? 1 : 0);
    return (contentHeight > 48 ? contentHeight : 48) + 12;
  }

  Widget _buildTitle(BuildContext context, VideoLibraryTabState state) {
    final title = state.pathSegments.isEmpty
        ? 'Video'
        : state.pathSegments.last;
    return Align(
      alignment: Alignment.centerLeft,
      child: MarqueeText(
        title,
        style: const TextStyle(fontSize: 19),
        styleMode: MarqueeStyle.pauseAndLoop,
      ),
    );
  }

  _VideoListingData? _listingData({
    required VideoLibraryScan library,
    required String currentPath,
    required VideoPageSettings settings,
    required _VisibilitySettingsKey visibilityKey,
    required Map<String, VideoIndexRecord> indexingRecords,
    required Map<String, VideoIndexRecord> statusRecords,
  }) {
    final cached = _memoizedListing;
    if (cached != null &&
        identical(_memoizedSourceLibrary, library) &&
        cached.visibilityKey == visibilityKey &&
        identical(_memoizedSourceStatusRecords, statusRecords)) {
      if (!identical(cached.settings, settings) ||
          !identical(cached.indexingRecords, indexingRecords)) {
        _sortedEntriesByKey.clear();
        _memoizedListing = cached.withSettingsAndIndexing(
          settings,
          indexingRecords,
        );
      }
      return _listingForPath(_memoizedListing!, currentPath);
    }
    if (_listingError != null) {
      if (identical(_pendingLibrary, library) &&
          _pendingVisibilityKey == visibilityKey &&
          identical(_pendingStatusRecords, statusRecords)) {
        return null;
      }
      _listingError = null;
    }
    if (_listingBuildPending &&
        identical(_pendingLibrary, library) &&
        _pendingVisibilityKey == visibilityKey &&
        identical(_pendingStatusRecords, statusRecords)) {
      if (cached == null) return null;
      return _listingForPath(cached, currentPath);
    }

    _sortedEntriesByKey.clear();
    _listingBuildPending = true;
    _pendingLibrary = library;
    _pendingVisibilityKey = visibilityKey;
    _pendingStatusRecords = statusRecords;
    final generation = ++_listingBuildGeneration;
    final timer = Stopwatch()..start();
    unawaited(
      compute(_buildVideoListingTree, (
        library: library,
        settings: settings,
        visibilityKey: visibilityKey,
        statusRecords: statusRecords,
      )).then(
        (tree) {
          if (!mounted || generation != _listingBuildGeneration) return;
          if (kDebugMode) {
            debugPrint(
              'Video tree build: ${timer.elapsedMicroseconds}us '
              '(${tree.visibleVideos.length} videos, '
              '${tree.visibleFolders.length} folders)',
            );
          }
          setState(() {
            _memoizedListing = tree.withSettingsAndIndexing(
              ref.read(videoPageSettingsProvider),
              ref.read(videoIndexingProvider(widget.sessionId)).records,
              statusRecords: statusRecords,
            );
            _memoizedSourceLibrary = library;
            _memoizedSourceStatusRecords = statusRecords;
            _listingBuildPending = false;
            _listingError = null;
          });
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!mounted || generation != _listingBuildGeneration) return;
          debugPrint('Could not build the Video folder tree: $error');
          setState(() {
            _listingBuildPending = false;
            _listingError = error;
          });
        },
      ),
    );
    return null;
  }

  _VideoListingData _listingForPath(
    _VideoListingData data,
    String currentPath,
  ) {
    final settings = data.settings;
    final sortKey = [
      identityHashCode(data.library),
      identityHashCode(data.indexingRecords),
      identityHashCode(data.statusRecords),
      settings.viewMode,
      settings.sortField,
      settings.sortAscending,
      currentPath,
    ].join(':');
    final sortedEntries = _sortedEntriesByKey.putIfAbsent(sortKey, () {
      final folders = settings.viewMode == 'folders'
          ? List<VideoFolder>.of(
              data.foldersByParentPath[currentPath] ?? const [],
            )
          : settings.viewMode == 'allFolders' && currentPath.isEmpty
          ? data.visibleFolders
                .where(
                  (folder) =>
                      (data.directVideoCountsByFolder[folder.relativePath] ??
                          0) >
                      0,
                )
                .toList()
          : <VideoFolder>[];
      final videos = switch (settings.viewMode) {
        'files' => List<VideoFile>.of(data.visibleVideos),
        'allFolders' || 'folders' => List<VideoFile>.of(
          data.videosByParentPath[currentPath] ?? const [],
        ),
        _ => <VideoFile>[],
      };
      folders.sort(
        (left, right) => _compareFolders(
          left,
          right,
          settings.sortField,
          settings.sortAscending,
          data.directVideoCountsByFolder,
          data.videoSizesByFolder,
          data.latestPlayedByFolder,
        ),
      );
      videos.sort((left, right) {
        final leftInfo = data.indexingRecords[left.relativePath]?.information;
        final rightInfo = data.indexingRecords[right.relativePath]?.information;
        return _compareVideos(
          left,
          right,
          leftInfo,
          rightInfo,
          data.statusRecords[left.relativePath],
          data.statusRecords[right.relativePath],
          settings.sortField,
          settings.sortAscending,
        );
      });
      return [...folders, ...videos];
    });

    final result = _VideoListingData(
      library: data.library,
      currentPath: currentPath,
      settings: data.settings,
      visibilityKey: data.visibilityKey,
      indexingRecords: data.indexingRecords,
      statusRecords: data.statusRecords,
      visibleVideos: data.visibleVideos,
      visibleFolders: data.visibleFolders,
      directVideoCountsByFolder: data.directVideoCountsByFolder,
      videoSizesByFolder: data.videoSizesByFolder,
      latestPlayedByFolder: data.latestPlayedByFolder,
      folderStatusesByPath: data.folderStatusesByPath,
      childFolderCountsByPath: data.childFolderCountsByPath,
      foldersByParentPath: data.foldersByParentPath,
      videosByParentPath: data.videosByParentPath,
      entries: sortedEntries,
    );
    _memoizedListing = result;
    return result;
  }

  Widget _buildBody(
    BuildContext context,
    VideoLibraryTabState state,
    VideoPageSettings settings,
    VideoIndexingState indexing,
    Map<String, VideoIndexRecord> statusRecords,
  ) {
    if (state.library == null && (state.isLoading || !state.hasLoaded)) {
      return const Center(child: CircularProgressIndicator());
    }
    if (state.permissionDenied) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Storage access is required to scan videos'),
            const SizedBox(height: 8),
            TextButton(
              onPressed: _showStoragePermissionPrompt,
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
    }
    if (state.error != null && state.library == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Could not load videos: ${state.error}'),
              const SizedBox(height: 12),
              TextButton.icon(
                onPressed: _refresh,
                icon: const Icon(Icons.refresh, size: 20),
                label: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
    }

    final library = state.library;
    if (library == null) return const Center(child: Text('No videos found'));
    final currentPath = state.folderPath;
    final appSettings = ref.watch(appSettingsProvider);
    final visibilityKey = _VisibilitySettingsKey(
      showHidden: settings.showHiddenFilesAndFolders,
      recognizeNomedia: settings.recognizeNomedia,
      hideAndroidFolders: appSettings.hideAndroidFoldersInCategoryPages,
      blacklistedPaths: appSettings.blacklistedPaths,
      whitelistedPaths: appSettings.whitelistedPaths,
    );
    final listing = _listingData(
      library: library,
      currentPath: currentPath,
      settings: settings,
      visibilityKey: visibilityKey,
      indexingRecords: indexing.records,
      statusRecords: statusRecords,
    );
    if (listing == null) {
      final error = _listingError;
      if (error == null) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Could not build the Video folder tree: $error'),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () => setState(() {
                  _listingError = null;
                  _listingBuildPending = false;
                }),
                child: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
    }
    final directVideoCountsByFolder = listing.directVideoCountsByFolder;
    final videoSizesByFolder = listing.videoSizesByFolder;
    final childFolderCountsByPath = listing.childFolderCountsByPath;
    final computedEntries = listing.entries;
    final entries = (_isScrolling || _isMenuOpen) && _stableEntries != null
        ? _stableEntries!
        : computedEntries;
    if (!_isScrolling && !_isMenuOpen) {
      _stableEntries = computedEntries;
    }
    Widget buildEntry(
      BuildContext itemContext,
      int index, {
      double? gridCellWidth,
    }) {
      final entry = entries[index];
      if (entry is VideoFolder) {
        return _VideoFolderRow(
          key: _folderRowKeys.putIfAbsent(entry.relativePath, GlobalKey.new),
          folder: entry,
          driveName: library.drive.name,
          childFolderCount: childFolderCountsByPath[entry.relativePath] ?? 0,
          directVideoCount: directVideoCountsByFolder[entry.relativePath] ?? 0,
          size: videoSizesByFolder[entry.relativePath] ?? 0,
          newVideoCount:
              directVideoCountsByFolder['new:${entry.relativePath}'] ?? 0,
          status:
              listing.folderStatusesByPath[entry.relativePath] ??
              VideoStatus.none,
          settings: settings,
          selected: _selectedPaths.contains('folder:${entry.relativePath}'),
          selectionMode: _selectionMode,
          isGrid: settings.layout == 'grid',
          gridCellWidth: gridCellWidth,
          onTap: () {
            if (_selectionMode) {
              _toggleSelection('folder:${entry.relativePath}');
              return;
            }
            final navigationTimer = Stopwatch()..start();
            ref
                .read(videoTabProvider(widget.sessionId).notifier)
                .openFolder(entry.relativePath);
            _stableEntries = null;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (kDebugMode) {
                debugPrint(
                  'Video folder navigation first frame: '
                  '${navigationTimer.elapsedMicroseconds}us',
                );
              }
            });
          },
          onLongPress: () => _beginSelection('folder:${entry.relativePath}'),
        );
      }
      final video = entry as VideoFile;
      return _VideoFileRow(
        key: _videoRowKeys.putIfAbsent(
          _absoluteVideoPath(library.drive.path, video.relativePath),
          GlobalKey.new,
        ),
        video: video,
        driveName: library.drive.name,
        settings: settings,
        status: statusRecords[video.relativePath],
        selected: _selectedPaths.contains('file:${video.relativePath}'),
        selectionMode: _selectionMode,
        isGrid: settings.layout == 'grid',
        gridCellWidth: gridCellWidth,
        onTap: () {
          if (_selectionMode) {
            _toggleSelection('file:${video.relativePath}');
          } else {
            _openVideo(
              video,
              _buildPlayerItems(
                entries.whereType<VideoFile>().toList(),
                library.drive.path,
                indexing.records,
              ),
            );
          }
        },
        onLongPress: () => _beginSelection('file:${video.relativePath}'),
        onOptions: (action) => _showVideoAction(video, action),
        onMenuStateChanged: setVideoMenuOpen,
      );
    }

    if (entries.isEmpty) {
      return Column(
        children: [
          if (state.error != null) _VideoRefreshError(error: state.error!),
          if (indexing.isIndexing) _IndexingProgress(indexing: indexing),
          const Expanded(child: Center(child: Text('No videos found'))),
        ],
      );
    }
    return Column(
      children: [
        if (state.error != null) _VideoRefreshError(error: state.error!),
        if (indexing.isIndexing || indexing.error != null)
          _IndexingProgress(indexing: indexing),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              final scrolling = switch (notification) {
                ScrollStartNotification() => true,
                ScrollEndNotification() => false,
                _ => null,
              };
              if (scrolling != null && scrolling != _isScrolling) {
                setState(() => _isScrolling = scrolling);
              }
              return false;
            },
            child: Scrollbar(
              controller: _itemsScrollController,
              thumbVisibility: true,
              interactive: true,
              child: settings.layout == 'grid'
                  ? LayoutBuilder(
                      builder: (context, constraints) {
                        final usableWidth = constraints.maxWidth - 16;
                        final columns = (usableWidth / 220).floor().clamp(2, 6);
                        final spacing = fontScaledSpacing(context, 8);
                        final cellWidth =
                            (usableWidth - spacing * (columns - 1)) / columns;
                        final settingsScale = fontScaledSpacing(context, 1);
                        final videoDetailFields = [
                          settings.showResolution,
                          settings.showFrameRate,
                          settings.showFileExtension,
                          settings.showSize,
                          settings.showDate,
                          settings.showPlayedTime,
                        ].where((enabled) => enabled).length;
                        final videoCellHeight =
                            (cellWidth - 24) * 9 / 16 +
                            settingsScale *
                                (4 +
                                    36 +
                                    videoDetailFields * 14 +
                                    (settings.showPath ? 14 : 0) +
                                    (settings.showLength &&
                                            !settings.displayLengthOverThumbnail
                                        ? 14
                                        : 0));
                        final folderDetailFields =
                            (settings.showContents ? 2 : 0) +
                            (settings.showSize ? 1 : 0) +
                            (settings.showDate ? 1 : 0);
                        final folderCellHeight =
                            (cellWidth - 16) * 9 / 16 +
                            settingsScale *
                                (16 +
                                    4 +
                                    28 +
                                    folderDetailFields * 14 +
                                    (settings.showPath ? 14 : 0));
                        final gridCellHeight = videoCellHeight.clamp(
                          folderCellHeight,
                          double.infinity,
                        );
                        return GridView.builder(
                          controller: _itemsScrollController,
                          padding: const EdgeInsets.all(8),
                          itemCount: entries.length,
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                crossAxisSpacing: spacing,
                                mainAxisSpacing: spacing,
                                mainAxisExtent: gridCellHeight,
                              ),
                          itemBuilder: (context, index) => buildEntry(
                            context,
                            index,
                            gridCellWidth: cellWidth,
                          ),
                        );
                      },
                    )
                  : ListView.builder(
                      controller: _itemsScrollController,
                      itemCount: entries.length,
                      itemBuilder: (context, index) =>
                          buildEntry(context, index),
                    ),
            ),
          ),
        ),
      ],
    );
  }

  bool _isVisibleFile(VideoFile file, VideoPageSettings settings) {
    final appSettings = ref.read(appSettingsProvider);
    final root = ref
        .read(videoTabProvider(widget.sessionId))
        .library
        ?.drive
        .path;
    final path = root == null
        ? file.relativePath
        : _absoluteVideoPath(root, file.relativePath);
    return FileVisibility.shouldShow(
          path: path,
          isDirectory: false,
          showHiddenFiles: settings.showHiddenFilesAndFolders,
          blacklistedPaths: appSettings.blacklistedPaths,
          whitelistedPaths: appSettings.whitelistedPaths,
        ) &&
        (!settings.recognizeNomedia || !file.isInsideNomedia) &&
        (!appSettings.hideAndroidFoldersInCategoryPages ||
            !SharedStorageScanScope.isInsideAndroidFolder(file.relativePath));
  }

  bool _isVisibleFolder(VideoFolder folder, VideoPageSettings settings) {
    final appSettings = ref.read(appSettingsProvider);
    final root = ref
        .read(videoTabProvider(widget.sessionId))
        .library
        ?.drive
        .path;
    final path = root == null
        ? folder.relativePath
        : _absoluteVideoPath(root, folder.relativePath);
    return FileVisibility.shouldShow(
          path: path,
          isDirectory: true,
          showHiddenFiles: settings.showHiddenFilesAndFolders,
          blacklistedPaths: appSettings.blacklistedPaths,
          whitelistedPaths: appSettings.whitelistedPaths,
        ) &&
        (!settings.recognizeNomedia || !folder.isInsideNomedia) &&
        (!appSettings.hideAndroidFoldersInCategoryPages ||
            !SharedStorageScanScope.isInsideAndroidFolder(folder.relativePath));
  }

  SearchScope? _searchScope(VideoLibraryTabState state) {
    final library = state.library;
    if (library == null) return null;
    return SearchScope.forLocation(
      driveId: library.drive.id,
      relativePath: state.folderPath,
      driveName: library.drive.name,
      folderName: state.pathSegments.isEmpty
          ? library.drive.name
          : state.pathSegments.last,
      category: SearchCategory.videos,
    );
  }

  Future<void> _onSearchResultSelected(SearchResult result) async {
    if (!result.isDirectory) return;
    if (ref.read(videoPageSettingsProvider).viewMode == 'files') return;
    final state = ref.read(videoTabProvider(widget.sessionId));
    final library = state.library;
    if (library == null) return;
    final root = _normalizePath(library.drive.path);
    final path = _normalizePath(result.path);
    if (!path.startsWith('$root/')) return;
    final relativePath = path.substring(root.length + 1);
    if (ref.read(appSettingsProvider).hideAndroidFoldersInCategoryPages &&
        SharedStorageScanScope.isInsideAndroidFolder(relativePath)) {
      return;
    }
    final folders = library.folders.where(
      (folder) => folder.relativePath == relativePath,
    );
    if (folders.isEmpty) return;
    ref
        .read(videoTabProvider(widget.sessionId).notifier)
        .openFolder(relativePath);
  }

  String _normalizePath(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

  Widget _compactIconButton({
    Key? key,
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    double iconSize = 20,
    VoidCallback? onLongPress,
  }) => SizedBox(
    width: 36,
    height: 36,
    child: IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      icon: onLongPress == null
          ? Icon(icon, size: iconSize)
          : RawGestureDetector(
              gestures: {
                LongPressGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      LongPressGestureRecognizer
                    >(
                      () => LongPressGestureRecognizer(
                        duration: selectionLongPressDelay,
                      ),
                      (recognizer) => recognizer.onLongPress = onLongPress,
                    ),
              },
              child: Icon(icon, size: iconSize),
            ),
    ),
  );
}

@immutable
class _VisibilitySettingsKey {
  const _VisibilitySettingsKey({
    required this.showHidden,
    required this.recognizeNomedia,
    required this.hideAndroidFolders,
    required this.blacklistedPaths,
    required this.whitelistedPaths,
  });

  final bool showHidden;
  final bool recognizeNomedia;
  final bool hideAndroidFolders;
  final List<String> blacklistedPaths;
  final List<String> whitelistedPaths;

  @override
  bool operator ==(Object other) =>
      other is _VisibilitySettingsKey &&
      showHidden == other.showHidden &&
      recognizeNomedia == other.recognizeNomedia &&
      hideAndroidFolders == other.hideAndroidFolders &&
      listEquals(blacklistedPaths, other.blacklistedPaths) &&
      listEquals(whitelistedPaths, other.whitelistedPaths);

  @override
  int get hashCode => Object.hash(
    showHidden,
    recognizeNomedia,
    hideAndroidFolders,
    Object.hashAll(blacklistedPaths),
    Object.hashAll(whitelistedPaths),
  );
}

class _VideoListingData {
  const _VideoListingData({
    required this.library,
    required this.currentPath,
    required this.settings,
    required this.visibilityKey,
    required this.indexingRecords,
    required this.statusRecords,
    required this.visibleVideos,
    required this.visibleFolders,
    required this.directVideoCountsByFolder,
    required this.videoSizesByFolder,
    required this.latestPlayedByFolder,
    required this.folderStatusesByPath,
    required this.childFolderCountsByPath,
    required this.foldersByParentPath,
    required this.videosByParentPath,
    required this.entries,
  });

  final VideoLibraryScan library;
  final String currentPath;
  final VideoPageSettings settings;
  final _VisibilitySettingsKey visibilityKey;
  final Map<String, VideoIndexRecord> indexingRecords;
  final Map<String, VideoIndexRecord> statusRecords;
  final List<VideoFile> visibleVideos;
  final List<VideoFolder> visibleFolders;
  final Map<String, int> directVideoCountsByFolder;
  final Map<String, int> videoSizesByFolder;
  final Map<String, DateTime> latestPlayedByFolder;
  final Map<String, VideoStatus> folderStatusesByPath;
  final Map<String, int> childFolderCountsByPath;
  final Map<String, List<VideoFolder>> foldersByParentPath;
  final Map<String, List<VideoFile>> videosByParentPath;
  final List<Object> entries;

  _VideoListingData withSettingsAndIndexing(
    VideoPageSettings settings,
    Map<String, VideoIndexRecord> records, {
    Map<String, VideoIndexRecord>? statusRecords,
  }) => _VideoListingData(
    library: library,
    currentPath: currentPath,
    settings: settings,
    visibilityKey: visibilityKey,
    indexingRecords: records,
    statusRecords: statusRecords ?? this.statusRecords,
    visibleVideos: visibleVideos,
    visibleFolders: visibleFolders,
    directVideoCountsByFolder: directVideoCountsByFolder,
    videoSizesByFolder: videoSizesByFolder,
    latestPlayedByFolder: latestPlayedByFolder,
    folderStatusesByPath: folderStatusesByPath,
    childFolderCountsByPath: childFolderCountsByPath,
    foldersByParentPath: foldersByParentPath,
    videosByParentPath: videosByParentPath,
    entries: entries,
  );
}

_VideoListingData _buildVideoListingTree(
  ({
    VideoLibraryScan library,
    VideoPageSettings settings,
    _VisibilitySettingsKey visibilityKey,
    Map<String, VideoIndexRecord> statusRecords,
  })
  input,
) {
  final library = input.library;
  final settings = input.settings;
  final visibilityKey = input.visibilityKey;
  final statusRecords = input.statusRecords;
  final visibleVideos = library.videos
      .where((video) {
        final path = _absoluteVideoPath(library.drive.path, video.relativePath);
        return FileVisibility.shouldShow(
              path: path,
              isDirectory: false,
              showHiddenFiles: visibilityKey.showHidden,
              blacklistedPaths: visibilityKey.blacklistedPaths,
              whitelistedPaths: visibilityKey.whitelistedPaths,
            ) &&
            (!settings.recognizeNomedia || !video.isInsideNomedia) &&
            (!visibilityKey.hideAndroidFolders ||
                !SharedStorageScanScope.isInsideAndroidFolder(
                  video.relativePath,
                ));
      })
      .toList(growable: false);
  final foldersContainingVisibleVideos = <String>{};
  final videoSizesByFolder = <String, int>{};
  final directVideoCountsByFolder = <String, int>{};
  final latestPlayedByFolder = <String, DateTime>{};
  final folderVideoStatuses = <String, Map<VideoStatus, int>>{};
  for (final video in visibleVideos) {
    var parent = video.parentRelativePath;
    if (statusRecords[video.relativePath]?.status == VideoStatus.newVideo) {
      while (parent.isNotEmpty) {
        directVideoCountsByFolder.update(
          'new:$parent',
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        final separator = parent.lastIndexOf('/');
        parent = separator < 0 ? '' : parent.substring(0, separator);
      }
      parent = video.parentRelativePath;
    }
    if (parent.isNotEmpty) {
      directVideoCountsByFolder.update(
        parent,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }
    while (parent.isNotEmpty) {
      foldersContainingVisibleVideos.add(parent);
      videoSizesByFolder.update(
        parent,
        (size) => size + video.size,
        ifAbsent: () => video.size,
      );
      final playedAt = statusRecords[video.relativePath]?.playedAt;
      if (playedAt != null &&
          (latestPlayedByFolder[parent]?.isBefore(playedAt) ?? true)) {
        latestPlayedByFolder[parent] = playedAt;
      }
      folderVideoStatuses
          .putIfAbsent(parent, () => <VideoStatus, int>{})
          .update(
            statusRecords[video.relativePath]?.status ?? VideoStatus.none,
            (count) => count + 1,
            ifAbsent: () => 1,
          );
      final separator = parent.lastIndexOf('/');
      parent = separator < 0 ? '' : parent.substring(0, separator);
    }
  }
  final visibleFolders = library.folders
      .where((folder) {
        final path = _absoluteVideoPath(
          library.drive.path,
          folder.relativePath,
        );
        return FileVisibility.shouldShow(
              path: path,
              isDirectory: true,
              showHiddenFiles: visibilityKey.showHidden,
              blacklistedPaths: visibilityKey.blacklistedPaths,
              whitelistedPaths: visibilityKey.whitelistedPaths,
            ) &&
            (!settings.recognizeNomedia || !folder.isInsideNomedia) &&
            (!visibilityKey.hideAndroidFolders ||
                !SharedStorageScanScope.isInsideAndroidFolder(
                  folder.relativePath,
                )) &&
            foldersContainingVisibleVideos.contains(folder.relativePath);
      })
      .toList(growable: false);
  final childFolderCountsByPath = <String, int>{};
  final foldersByParentPath = <String, List<VideoFolder>>{};
  for (final folder in visibleFolders) {
    final separator = folder.relativePath.lastIndexOf('/');
    final parent = separator < 0
        ? ''
        : folder.relativePath.substring(0, separator);
    foldersByParentPath.putIfAbsent(parent, () => []).add(folder);
    childFolderCountsByPath.update(
      parent,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
  }
  final videosByParentPath = <String, List<VideoFile>>{};
  for (final video in visibleVideos) {
    videosByParentPath
        .putIfAbsent(video.parentRelativePath, () => [])
        .add(video);
  }
  return _VideoListingData(
    library: library,
    currentPath: '',
    settings: settings,
    visibilityKey: visibilityKey,
    indexingRecords: const {},
    statusRecords: statusRecords,
    visibleVideos: visibleVideos,
    visibleFolders: visibleFolders,
    directVideoCountsByFolder: directVideoCountsByFolder,
    videoSizesByFolder: videoSizesByFolder,
    latestPlayedByFolder: latestPlayedByFolder,
    folderStatusesByPath: {
      for (final entry in folderVideoStatuses.entries)
        entry.key: _aggregateVideoFolderStatus(entry.value),
    },
    childFolderCountsByPath: childFolderCountsByPath,
    foldersByParentPath: foldersByParentPath,
    videosByParentPath: videosByParentPath,
    entries: const [],
  );
}

VideoStatus _aggregateVideoFolderStatus(Map<VideoStatus, int> counts) {
  if ((counts[VideoStatus.lastPlayed] ?? 0) > 0) {
    return VideoStatus.lastPlayed;
  }
  if ((counts[VideoStatus.inProgress] ?? 0) > 0) {
    return VideoStatus.inProgress;
  }
  final relevantCount =
      (counts[VideoStatus.none] ?? 0) + (counts[VideoStatus.finished] ?? 0);
  if (relevantCount > 0 &&
      (counts[VideoStatus.finished] ?? 0) == relevantCount) {
    return VideoStatus.finished;
  }
  return VideoStatus.none;
}

Widget _newVideoBorder(double radius) => IgnorePointer(
  child: DecoratedBox(
    decoration: BoxDecoration(
      border: Border.all(color: const Color(0xFFE53935), width: 2),
      borderRadius: BorderRadius.circular(radius),
    ),
  ),
);

class _VideoFileRow extends ConsumerStatefulWidget {
  const _VideoFileRow({
    super.key,
    required this.video,
    required this.driveName,
    required this.settings,
    required this.selected,
    required this.selectionMode,
    required this.isGrid,
    required this.gridCellWidth,
    required this.onTap,
    required this.onLongPress,
    required this.onOptions,
    required this.onMenuStateChanged,
    this.status,
  });

  final VideoFile video;
  final String driveName;
  final VideoPageSettings settings;
  final bool selected;
  final bool selectionMode;
  final bool isGrid;
  final double? gridCellWidth;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final ValueChanged<String> onOptions;
  final ValueChanged<bool> onMenuStateChanged;
  final VideoIndexRecord? status;

  @override
  ConsumerState<_VideoFileRow> createState() => _VideoFileRowState();
}

class _VideoFileRowState extends ConsumerState<_VideoFileRow> {
  late final VideoInformationService _videoInformationService;
  VideoInformation? _information;
  VideoIndexRecord? _record;
  Uint8List? _thumbnail;
  bool _thumbnailFailed = false;
  int _thumbnailGeneration = 0;
  Timer? _selectionTimer;
  bool _longPressTriggered = false;
  bool _tapOnOptions = false;

  @override
  void initState() {
    super.initState();
    _videoInformationService = ref.read(videoInformationProvider);
    _record = widget.status;
    _scheduleMediaLoads();
  }

  @override
  void didUpdateWidget(covariant _VideoFileRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final videoChanged =
        oldWidget.video.driveId != widget.video.driveId ||
        oldWidget.video.relativePath != widget.video.relativePath ||
        oldWidget.video.size != widget.video.size ||
        oldWidget.video.modified != widget.video.modified;
    final thumbnailSizeChanged =
        oldWidget.isGrid != widget.isGrid ||
        (widget.isGrid &&
            oldWidget.gridCellWidth?.round() != widget.gridCellWidth?.round());
    if (videoChanged || thumbnailSizeChanged) {
      ref.read(videoInformationProvider).cancelPending(oldWidget.video);
      if (videoChanged) {
        _information = null;
        _record = widget.status;
      }
      if (videoChanged || thumbnailSizeChanged) {
        _thumbnail = null;
        _thumbnailFailed = false;
        _scheduleMediaLoads();
      }
    }
    if (!oldWidget.settings.showThumbnail &&
        widget.settings.showThumbnail &&
        _thumbnail == null &&
        !_thumbnailFailed) {
      _scheduleMediaLoads();
    }
  }

  void _scheduleMediaLoads() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final settings = widget.settings;
      if (settings.showResolution ||
          settings.showFrameRate ||
          settings.showLength ||
          videoSortNeedsInformation(settings.sortField)) {
        unawaited(_loadInformation());
      }
      if (settings.showThumbnail) unawaited(_loadThumbnail());
    });
  }

  Future<void> _loadInformation() async {
    try {
      final record = await ref
          .read(videoInformationProvider)
          .getInformation(widget.video);
      if (mounted) {
        setState(() {
          _record = record;
          _information = record?.information;
        });
      }
    } catch (error) {
      debugPrint('Could not load video information: $error');
    }
  }

  Future<void> _loadThumbnail() async {
    final generation = ++_thumbnailGeneration;
    try {
      final width = widget.isGrid
          ? (((widget.gridCellWidth ?? 220) - 24).round() * 2)
          : 160;
      final thumbnail = await ref
          .read(videoInformationProvider)
          .getThumbnail(
            widget.video,
            width: width,
            height: (width * 9 / 16).round(),
          );
      if (!mounted || generation != _thumbnailGeneration) return;
      setState(() {
        _thumbnail = thumbnail == null ? null : Uint8List.fromList(thumbnail);
        _thumbnailFailed = thumbnail == null;
      });
    } catch (error) {
      if (generation != _thumbnailGeneration) return;
      debugPrint('Could not generate a video thumbnail: $error');
      if (mounted) setState(() => _thumbnailFailed = true);
    }
  }

  Widget _buildGridContent(
    BuildContext context,
    ThemeData theme,
    String name,
    Color nameColor,
    List<String> details,
    String path,
    String? duration,
    bool isNew,
  ) {
    final settings = widget.settings;
    final contentWidth = (widget.gridCellWidth ?? 220) - 24;
    final thumbnailHeight = contentWidth * 9 / 16;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: thumbnailHeight,
          child: Stack(
            fit: StackFit.expand,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: settings.showThumbnail && _thumbnail != null
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: Image.memory(
                          _thumbnail!,
                          fit: BoxFit.cover,
                          cacheWidth: contentWidth.round() * 2,
                          cacheHeight: (thumbnailHeight * 2).round(),
                          errorBuilder: (_, _, _) => Icon(
                            Icons.play_arrow,
                            size: 56,
                            color: fileTypeColor(context, FileTypeColor.video),
                          ),
                        ),
                      )
                    : Center(
                        child: Icon(
                          Icons.play_arrow,
                          size: 56,
                          color: fileTypeColor(context, FileTypeColor.video),
                        ),
                      ),
              ),
              if (duration != null && settings.displayLengthOverThumbnail)
                Positioned(
                  right: 4,
                  bottom: 4,
                  child: _DurationBadge(duration: duration),
                ),
              if (widget.selectionMode)
                Positioned(
                  left: 0,
                  top: 0,
                  child: Checkbox(
                    value: widget.selected,
                    onChanged: (_) => widget.onTap(),
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              if (!widget.selectionMode)
                Positioned(
                  right: 0,
                  top: 0,
                  child: Material(
                    color: theme.colorScheme.surface.withValues(alpha: 0.8),
                    shape: const CircleBorder(),
                    child: SizedBox(
                      width: 36,
                      height: 36,
                      child: ContentSizedMenuButton<String>(
                        builder: (context, openMenu) => IconButton(
                          tooltip: 'Video options',
                          padding: EdgeInsets.zero,
                          iconSize: 20,
                          onPressed: openMenu,
                          icon: const Icon(Icons.more_vert),
                        ),
                        onOpened: () => widget.onMenuStateChanged(true),
                        onCanceled: () => widget.onMenuStateChanged(false),
                        onSelected: (value) {
                          widget.onMenuStateChanged(false);
                          widget.onOptions(value);
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                            value: 'label',
                            child: Text('Update Tag'),
                          ),
                          PopupMenuItem(value: 'rename', child: Text('Rename')),
                          PopupMenuItem(value: 'delete', child: Text('Delete')),
                          PopupMenuItem(
                            value: 'properties',
                            child: Text('Properties'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (isNew) Positioned.fill(child: _newVideoBorder(6)),
            ],
          ),
        ),
        SizedBox(height: fontScaledSpacing(context, 4)),
        _VideoNameText(
          name: name,
          settings: settings,
          color: nameColor,
          isVideo: true,
        ),
        if (details.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: fontScaledSpacing(context, 2)),
            child: Text(details.join(' · '), style: _detailStyle(theme)),
          ),
        if (settings.showPath)
          Padding(
            padding: EdgeInsets.only(top: fontScaledSpacing(context, 1)),
            child: MarqueeText(
              path,
              style: _pathStyle(theme),
              styleMode: MarqueeStyle.pauseAndLoop,
            ),
          ),
        if (duration != null && !settings.displayLengthOverThumbnail)
          Align(
            alignment: Alignment.centerRight,
            child: Text(duration, style: _detailStyle(theme)),
          ),
      ],
    );
  }

  @override
  void dispose() {
    _selectionTimer?.cancel();
    _videoInformationService.cancelPending(widget.video);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(videoStatusRefreshProvider, (_, _) => _loadInformation());
    final settings = widget.settings;
    final video = widget.video;
    final theme = Theme.of(context);
    final name = _videoDisplayName(
      displayFileName(
        video.name,
        showExtension: ref.watch(appSettingsProvider).showFileExtension,
        isDirectory: false,
      ),
      settings,
    );
    final details = <String>[];
    if (settings.showResolution) {
      final resolution = _information?.resolutionLabel;
      if (resolution != null) details.add(resolution);
    }
    final frameRate = _information?.frameRate;
    if (settings.showFrameRate && frameRate != null) {
      details.add('${_formatFrameRate(frameRate)} fps');
    }
    if (settings.showFileExtension && video.extension.isNotEmpty) {
      details.add(video.extension.substring(1).toUpperCase());
    }
    if (settings.showSize) details.add(formatBytes(video.size));
    if (settings.showDate) details.add(_dateLabel(video.modified));
    final path = _videoPath(widget.driveName, video.parentRelativePath);
    final playedAt = _record?.playedAt;
    if (settings.showPlayedTime && playedAt != null) {
      details.add(
        _playedTimeLabel(
          playedAt,
          ref.watch(appSettingsProvider).use24HourTime,
        ),
      );
    }
    final duration = settings.showLength
        ? _formatDuration(_information?.durationMilliseconds)
        : null;

    final nameColor = switch (_record?.status) {
      VideoStatus.lastPlayed => theme.colorScheme.error,
      VideoStatus.inProgress =>
        theme.brightness == Brightness.dark
            ? Colors.lightBlue.shade400
            : Colors.lightBlue.shade700,
      VideoStatus.finished =>
        theme.brightness == Brightness.dark
            ? Colors.grey.shade700
            : Colors.grey.shade600,
      _ => theme.colorScheme.onSurface,
    };
    final isNew = _record?.status == VideoStatus.newVideo;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (details) {
        _longPressTriggered = false;
        _tapOnOptions =
            widget.isGrid &&
            details.localPosition.dx >= (widget.gridCellWidth ?? 0) - 48 &&
            details.localPosition.dy < 48;
        _selectionTimer?.cancel();
        _selectionTimer = Timer(selectionLongPressDelay, () {
          if (!mounted) return;
          _longPressTriggered = true;
          widget.onLongPress();
        });
      },
      onTapUp: (_) {
        _selectionTimer?.cancel();
        if (!_longPressTriggered && !_tapOnOptions) widget.onTap();
        _longPressTriggered = false;
        _tapOnOptions = false;
      },
      onTapCancel: () {
        _selectionTimer?.cancel();
        _longPressTriggered = false;
        _tapOnOptions = false;
      },
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: widget.selected
              ? theme.colorScheme.secondaryContainer.withValues(alpha: 0.35)
              : null,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: fontScaledSpacing(context, 6),
                ),
                child: widget.isGrid
                    ? _buildGridContent(
                        context,
                        theme,
                        name,
                        nameColor,
                        details,
                        path,
                        duration,
                        isNew,
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (widget.selectionMode)
                            SizedBox(
                              width: 36,
                              height: 48,
                              child: Checkbox(
                                value: widget.selected,
                                onChanged: (_) => widget.onTap(),
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          if (settings.showThumbnail)
                            SizedBox(
                              width: 80,
                              height: 48,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  if (_thumbnail == null)
                                    Icon(
                                      Icons.play_arrow,
                                      size: 20,
                                      color: fileTypeColor(
                                        context,
                                        FileTypeColor.video,
                                      ),
                                    )
                                  else
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: Image.memory(
                                        _thumbnail!,
                                        width: 80,
                                        height: 48,
                                        fit: BoxFit.cover,
                                        cacheWidth: 160,
                                        cacheHeight: 96,
                                        errorBuilder: (_, _, _) => Icon(
                                          Icons.play_arrow,
                                          size: 20,
                                          color: fileTypeColor(
                                            context,
                                            FileTypeColor.video,
                                          ),
                                        ),
                                      ),
                                    ),
                                  if (duration != null &&
                                      settings.displayLengthOverThumbnail)
                                    Positioned(
                                      right: 2,
                                      bottom: 2,
                                      child: _DurationBadge(duration: duration),
                                    ),
                                  if (isNew)
                                    Positioned.fill(child: _newVideoBorder(4)),
                                ],
                              ),
                            )
                          else
                            SizedBox(
                              width: 80,
                              height: 48,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Icon(
                                    Icons.play_arrow,
                                    size: 20,
                                    color: fileTypeColor(
                                      context,
                                      FileTypeColor.video,
                                    ),
                                  ),
                                  if (isNew)
                                    Positioned.fill(child: _newVideoBorder(4)),
                                ],
                              ),
                            ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _VideoNameText(
                                  name: name,
                                  settings: settings,
                                  color: nameColor,
                                  isVideo: true,
                                ),
                                if (details.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      details.join(' · '),
                                      style: _detailStyle(theme),
                                    ),
                                  ),
                                if (settings.showPath)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 1),
                                    child: MarqueeText(
                                      path,
                                      style: _pathStyle(theme),
                                      styleMode: MarqueeStyle.pauseAndLoop,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (duration != null &&
                              !settings.displayLengthOverThumbnail) ...[
                            const SizedBox(width: 6),
                            Padding(
                              padding: const EdgeInsets.only(top: 30),
                              child: Text(duration, style: _detailStyle(theme)),
                            ),
                          ],
                          if (!widget.selectionMode)
                            SizedBox(
                              width: 32,
                              height: 48,
                              child: ContentSizedMenuButton<String>(
                                builder: (context, openMenu) => IconButton(
                                  tooltip: 'Video options',
                                  padding: EdgeInsets.zero,
                                  iconSize: 20,
                                  onPressed: openMenu,
                                  icon: const Icon(Icons.more_vert),
                                ),
                                onOpened: () => widget.onMenuStateChanged(true),
                                onCanceled: () =>
                                    widget.onMenuStateChanged(false),
                                onSelected: (value) {
                                  widget.onMenuStateChanged(false);
                                  widget.onOptions(value);
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'label',
                                    child: Text('Update Tag'),
                                  ),
                                  PopupMenuItem(
                                    value: 'rename',
                                    child: Text('Rename'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text('Delete'),
                                  ),
                                  PopupMenuItem(
                                    value: 'properties',
                                    child: Text('Properties'),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VideoFolderRow extends StatelessWidget {
  const _VideoFolderRow({
    super.key,
    required this.folder,
    required this.driveName,
    required this.childFolderCount,
    required this.directVideoCount,
    required this.size,
    required this.newVideoCount,
    required this.status,
    required this.settings,
    required this.selected,
    required this.selectionMode,
    required this.isGrid,
    required this.gridCellWidth,
    required this.onTap,
    required this.onLongPress,
  });

  final VideoFolder folder;
  final String driveName;
  final int childFolderCount;
  final int directVideoCount;
  final int size;
  final int newVideoCount;
  final VideoStatus status;
  final VideoPageSettings settings;
  final bool selected;
  final bool selectionMode;
  final bool isGrid;
  final double? gridCellWidth;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = _videoDisplayName(folder.name, settings);
    final labelColor = switch (status) {
      VideoStatus.lastPlayed => theme.colorScheme.error,
      VideoStatus.inProgress =>
        theme.brightness == Brightness.dark
            ? Colors.lightBlue.shade400
            : Colors.lightBlue.shade700,
      VideoStatus.finished =>
        theme.brightness == Brightness.dark
            ? Colors.grey.shade700
            : Colors.grey.shade600,
      _ => theme.colorScheme.onSurface,
    };
    final iconColor = status == VideoStatus.none
        ? fileTypeColor(context, FileTypeColor.folder)
        : labelColor;
    final details = <String>[];
    if (settings.showContents) {
      details.add('$childFolderCount folders - $directVideoCount videos');
    }
    if (settings.showSize) details.add(formatBytes(size));
    if (settings.showDate && folder.modified != null) {
      details.add(_dateLabel(folder.modified!));
    }
    final path = _videoPath(driveName, folder.relativePath);
    return _VideoItemGesture(
      onTap: onTap,
      onLongPress: onLongPress,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.colorScheme.secondaryContainer.withValues(alpha: 0.35)
              : null,
        ),
        child: isGrid
            ? Padding(
                padding: const EdgeInsets.all(8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      height: ((gridCellWidth ?? 220) - 16) * 9 / 16,
                      child: Stack(
                        children: [
                          Center(
                            child: Icon(
                              Icons.folder_outlined,
                              size: 64,
                              color: iconColor,
                            ),
                          ),
                          if (newVideoCount > 0)
                            Positioned(
                              top: 4,
                              right: 4,
                              child: _NewVideosBadge(count: newVideoCount),
                            ),
                          if (selectionMode)
                            Positioned(
                              top: 0,
                              left: 0,
                              child: Checkbox(
                                value: selected,
                                onChanged: (_) => onTap(),
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    _VideoNameText(
                      name: name,
                      settings: settings,
                      color: labelColor,
                    ),
                    if (details.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          details.join(' · '),
                          style: _detailStyle(theme),
                        ),
                      ),
                    if (settings.showPath)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: MarqueeText(
                          path,
                          style: _pathStyle(theme),
                          styleMode: MarqueeStyle.pauseAndLoop,
                        ),
                      ),
                  ],
                ),
              )
            : Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (selectionMode)
                      SizedBox(
                        width: 32,
                        height: 48,
                        child: Checkbox(
                          value: selected,
                          onChanged: (_) {},
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    SizedBox(
                      width: 80,
                      height: 48,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Align(
                            alignment: Alignment.center,
                            child: Icon(
                              Icons.folder_outlined,
                              size: 20,
                              color: iconColor,
                            ),
                          ),
                          if (newVideoCount > 0)
                            Positioned(
                              top: 4,
                              right: 12,
                              child: _NewVideosBadge(count: newVideoCount),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _VideoNameText(
                            name: name,
                            settings: settings,
                            color: labelColor,
                          ),
                          if (details.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                details.join(' · '),
                                style: _detailStyle(theme),
                              ),
                            ),
                          if (settings.showPath)
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: MarqueeText(
                                path,
                                style: _pathStyle(theme),
                                styleMode: MarqueeStyle.pauseAndLoop,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

class _VideoItemGesture extends StatefulWidget {
  const _VideoItemGesture({
    required this.onTap,
    required this.onLongPress,
    required this.child,
  });

  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final Widget child;

  @override
  State<_VideoItemGesture> createState() => _VideoItemGestureState();
}

class _VideoItemGestureState extends State<_VideoItemGesture> {
  Timer? _selectionTimer;
  bool _longPressTriggered = false;

  @override
  void dispose() {
    _selectionTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTapDown: (_) {
      _longPressTriggered = false;
      _selectionTimer?.cancel();
      _selectionTimer = Timer(selectionLongPressDelay, () {
        if (!mounted) return;
        _longPressTriggered = true;
        widget.onLongPress();
      });
    },
    onTapUp: (_) {
      _selectionTimer?.cancel();
      if (!_longPressTriggered) widget.onTap();
      _longPressTriggered = false;
    },
    onTapCancel: () {
      _selectionTimer?.cancel();
      _longPressTriggered = false;
    },
    child: widget.child,
  );
}

class _VideoNameText extends StatelessWidget {
  const _VideoNameText({
    required this.name,
    required this.settings,
    this.color,
    this.isVideo = false,
  });

  final String name;
  final VideoPageSettings settings;
  final Color? color;
  final bool isVideo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final nameStyle = _videoNameStyle(theme);
    final style = nameStyle?.copyWith(
      color: color ?? theme.colorScheme.onSurface,
      fontSize: (nameStyle.fontSize ?? 16) + (isVideo ? -1 : 0),
    );
    if (settings.scrollLongNames) {
      return MarqueeText(
        name,
        style: style,
        styleMode: MarqueeStyle.pauseAndLoop,
      );
    }
    return Text(name, style: style, softWrap: true);
  }
}

class _NewVideosBadge extends StatelessWidget {
  const _NewVideosBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) => Text(
    '$count',
    style: TextStyle(
      color: Theme.of(context).colorScheme.error,
      fontSize: 9,
      fontWeight: FontWeight.bold,
    ),
  );
}

class _DurationBadge extends StatelessWidget {
  const _DurationBadge({required this.duration});

  final String duration;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.inverseSurface.withValues(alpha: 0.82),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
        child: Text(
          duration,
          style: TextStyle(color: colors.onInverseSurface, fontSize: 9),
        ),
      ),
    );
  }
}

String _videoDisplayName(String name, VideoPageSettings settings) {
  final limit = settings.scrollLongNames ? 1000 : settings.nameCharacterLimit;
  if (name.length <= limit) return name;
  return '${name.substring(0, limit)}...';
}

String _videoPath(String driveName, String relativePath) {
  if (relativePath.isEmpty) return driveName;
  return '$driveName/$relativePath';
}

String _absoluteVideoPath(String root, String relativePath) {
  final normalizedRoot = root
      .replaceAll('\\', '/')
      .replaceFirst(RegExp(r'/+$'), '');
  return relativePath.isEmpty
      ? normalizedRoot
      : '$normalizedRoot/${relativePath.replaceAll('\\', '/')}';
}

String? _formatDuration(int? milliseconds) {
  if (milliseconds == null || milliseconds < 0) return null;
  final seconds = milliseconds ~/ 1000;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final remainder = seconds % 60;
  if (hours > 0) {
    return '${hours.toString().padLeft(2, '0')}:'
        '${minutes.toString().padLeft(2, '0')}:'
        '${remainder.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:'
      '${remainder.toString().padLeft(2, '0')}';
}

String _formatFrameRate(double frameRate) {
  if (frameRate == frameRate.roundToDouble()) {
    return frameRate.toInt().toString();
  }
  return frameRate.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '');
}

String _dateLabel(DateTime modified) =>
    '${modified.year.toString().padLeft(4, '0')}-'
    '${modified.month.toString().padLeft(2, '0')}-'
    '${modified.day.toString().padLeft(2, '0')}';

String _playedTimeLabel(DateTime playedAt, bool use24HourTime) =>
    '${_dateLabel(playedAt)} '
    '${formatClockTime(playedAt, use24HourTime: use24HourTime)}';

TextStyle? _videoNameStyle(ThemeData theme) => theme.textTheme.titleMedium
    ?.copyWith(fontSize: (theme.textTheme.titleMedium?.fontSize ?? 16) + 1);

TextStyle? _detailStyle(ThemeData theme) => theme.textTheme.bodySmall?.copyWith(
  fontSize: (theme.textTheme.titleMedium?.fontSize ?? 16) - 4,
  color: theme.colorScheme.onSurfaceVariant,
);

TextStyle? _pathStyle(ThemeData theme) => _detailStyle(theme);

int _compareOptional<T extends Comparable<T>>(
  T? left,
  T? right,
  bool ascending,
) {
  if (left == null) return right == null ? 0 : 1;
  if (right == null) return -1;
  final comparison = left.compareTo(right);
  return ascending ? comparison : -comparison;
}

int _compareFolders(
  VideoFolder left,
  VideoFolder right,
  String sortField,
  bool ascending,
  Map<String, int> directVideoCounts,
  Map<String, int> sizes,
  Map<String, DateTime> latestPlayed,
) {
  switch (sortField) {
    case 'date':
      return _compareFolderValue(
        left,
        right,
        left.modified,
        right.modified,
        ascending,
      );
    case 'size':
      return _compareOptional(
        sizes[left.relativePath],
        sizes[right.relativePath],
        ascending,
      );
    case 'path':
      final leftDirect = (directVideoCounts[left.relativePath] ?? 0) > 0;
      final rightDirect = (directVideoCounts[right.relativePath] ?? 0) > 0;
      final directOrder = leftDirect == rightDirect
          ? 0
          : leftDirect
          ? -1
          : 1;
      if (directOrder != 0) return ascending ? directOrder : -directOrder;
      final depthOrder = left.relativePath
          .split('/')
          .length
          .compareTo(right.relativePath.split('/').length);
      if (depthOrder != 0) return ascending ? depthOrder : -depthOrder;
      final pathOrder = compareStorageNames(
        left.relativePath,
        right.relativePath,
      );
      return ascending ? pathOrder : -pathOrder;
    case 'playedTime':
      return _compareFolderValue(
        left,
        right,
        latestPlayed[left.relativePath],
        latestPlayed[right.relativePath],
        ascending,
      );
    default:
      return compareStorageNames(left.name, right.name);
  }
}

int _compareVideos(
  VideoFile left,
  VideoFile right,
  VideoInformation? leftInfo,
  VideoInformation? rightInfo,
  VideoIndexRecord? leftRecord,
  VideoIndexRecord? rightRecord,
  String sortField,
  bool ascending,
) {
  switch (sortField) {
    case 'date':
      return _compareVideoValue(
        left,
        right,
        left.modified,
        right.modified,
        ascending,
      );
    case 'size':
      return _compareVideoValue(left, right, left.size, right.size, ascending);
    case 'length':
      return _compareVideoValue(
        left,
        right,
        leftInfo?.durationMilliseconds,
        rightInfo?.durationMilliseconds,
        ascending,
      );
    case 'resolution':
      return _compareVideoValue(
        left,
        right,
        leftInfo?.shorterDisplayedSide,
        rightInfo?.shorterDisplayedSide,
        ascending,
      );
    case 'frameRate':
      return _compareVideoValue(
        left,
        right,
        leftInfo?.frameRate,
        rightInfo?.frameRate,
        ascending,
      );
    case 'type':
      final comparison = compareStorageNames(left.extension, right.extension);
      return comparison == 0
          ? compareStorageNames(left.name, right.name)
          : ascending
          ? comparison
          : -comparison;
    case 'path':
      final depthOrder = left.relativePath
          .split('/')
          .length
          .compareTo(right.relativePath.split('/').length);
      if (depthOrder != 0) return ascending ? depthOrder : -depthOrder;
      final pathOrder = compareStorageNames(
        left.relativePath,
        right.relativePath,
      );
      return ascending ? pathOrder : -pathOrder;
    case 'playedTime':
      return _compareVideoValue(
        left,
        right,
        leftRecord?.playedAt,
        rightRecord?.playedAt,
        ascending,
      );
    case 'status':
      const statusOrder = {
        VideoStatus.newVideo: 0,
        VideoStatus.inProgress: 1,
        VideoStatus.none: 2,
        VideoStatus.lastPlayed: 3,
        VideoStatus.finished: 4,
      };
      final comparison = statusOrder[leftRecord?.status ?? VideoStatus.none]!
          .compareTo(statusOrder[rightRecord?.status ?? VideoStatus.none]!);
      if (comparison == 0) return compareStorageNames(left.name, right.name);
      return ascending ? comparison : -comparison;
    default:
      final comparison = compareStorageNames(left.name, right.name);
      return ascending ? comparison : -comparison;
  }
}

int _compareVideoValue<T extends Comparable<T>>(
  VideoFile left,
  VideoFile right,
  T? leftValue,
  T? rightValue,
  bool ascending,
) {
  if (leftValue == null) {
    return rightValue == null ? compareStorageNames(left.name, right.name) : 1;
  }
  if (rightValue == null) return -1;
  final comparison = leftValue.compareTo(rightValue);
  if (comparison == 0) return compareStorageNames(left.name, right.name);
  return ascending ? comparison : -comparison;
}

int _compareFolderValue<T extends Comparable<T>>(
  VideoFolder left,
  VideoFolder right,
  T? leftValue,
  T? rightValue,
  bool ascending,
) {
  if (leftValue == null) {
    return rightValue == null ? compareStorageNames(left.name, right.name) : 1;
  }
  if (rightValue == null) return -1;
  final comparison = leftValue.compareTo(rightValue);
  if (comparison == 0) return compareStorageNames(left.name, right.name);
  return ascending ? comparison : -comparison;
}

class _VideoRefreshError extends StatelessWidget {
  const _VideoRefreshError({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    child: Text(
      'Could not refresh videos: $error',
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: Theme.of(context).colorScheme.error,
      ),
    ),
  );
}

class _IndexingProgress extends StatelessWidget {
  const _IndexingProgress({required this.indexing});

  final VideoIndexingState indexing;

  @override
  Widget build(BuildContext context) {
    final error = indexing.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (indexing.isIndexing)
          LinearProgressIndicator(
            value: indexing.total == 0
                ? null
                : indexing.completed / indexing.total,
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Text(
            error == null
                ? 'Indexing ${_formatCount(indexing.completed)} / '
                      '${_formatCount(indexing.total)}'
                : 'Indexing ${_formatCount(indexing.completed)} / '
                      '${_formatCount(indexing.total)}; some video details '
                      'could not be read: $error',
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ),
      ],
    );
  }
}

String _formatCount(int value) {
  final digits = value.toString();
  final grouped = StringBuffer();
  for (var index = 0; index < digits.length; index++) {
    if (index > 0 && (digits.length - index) % 3 == 0) grouped.write(',');
    grouped.write(digits[index]);
  }
  return grouped.toString();
}
