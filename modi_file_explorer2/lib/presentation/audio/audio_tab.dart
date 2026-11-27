import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/audio_page_settings_provider.dart';
import '../../core/providers/audio_player_provider.dart';
import '../../core/providers/file_operations_provider.dart';
import '../../core/providers/file_type_categories_provider.dart';
import '../../core/providers/search_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/providers/storage_providers.dart';
import '../../core/tabs/tabs_manager.dart';
import '../../core/utils/display_file_name.dart';
import '../../core/utils/file_name_comparator.dart';
import '../../core/utils/file_type_colors.dart';
import '../../core/utils/format_bytes.dart';
import '../../core/filesystem/file_change_notifier.dart';
import '../../domain/entities/audio_play_mode.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/entities/audio_playlist.dart';
import '../../domain/entities/audio_track.dart';
import '../../domain/entities/audio_track_label.dart';
import '../../domain/entities/search_result.dart';
import '../../domain/entities/search_scope.dart';
import '../../domain/entities/storage_device.dart';
import '../../domain/repositories/audio_player_repository.dart';
import '../../domain/utils/file_visibility.dart';
import '../../domain/utils/shared_storage_scan_scope.dart';
import '../common/marquee_text.dart';
import '../common/name_entry_dialog.dart';
import '../common/open_audio_file.dart';
import 'audio_label_color.dart';
import 'audio_settings_page.dart';

class AudioTab extends ConsumerStatefulWidget {
  const AudioTab({super.key, required this.sessionId});

  final String sessionId;

  @override
  AudioTabState createState() => AudioTabState();
}

class AudioTabState extends ConsumerState<AudioTab>
    with AutomaticKeepAliveClientMixin<AudioTab>, WidgetsBindingObserver {
  static const _automaticRefreshInterval = Duration(minutes: 2);

  bool _loading = true;
  bool _loadInProgress = false;
  bool _refreshRequested = false;
  Object? _error;
  List<AudioTrack> _tracks = const [];
  List<String> _recentPaths = const [];
  List<AudioPlaylist> _playlists = const [];
  Map<String, AudioTrackLabel> _labels = const {};
  final Set<String> _selectedPaths = {};
  List<String> _pendingCopyPaths = const [];
  bool _selectionMode = false;
  StorageDevice? _drive;
  String _relativeFolder = '';
  String? _secondaryPage;
  AudioPlaylist? _openedPlaylist;
  DateTime? _lastSuccessfulScan;
  late final StreamSubscription<FileChangeEvent> _fileChangeSubscription;
  late final StreamSubscription<Map<String, AudioTrackLabel>>
  _audioLabelSubscription;
  Timer? _fileChangeRefreshTimer;
  Timer? _automaticRefreshTimer;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TabsManager.instance.addListener(_onTabsChanged);
    _fileChangeSubscription = FileChangeNotifier.instance.changes.listen(
      _onFileChangeEvent,
    );
    _audioLabelSubscription = ref
        .read(audioPlayerRepositoryProvider)
        .audioLabelChanges
        .listen((labels) {
          if (!mounted) return;
          setState(() => _labels = _normalizeLabels(labels));
        });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_load());
      _scheduleAutomaticRefresh();
    });
  }

  Future<void> _load({bool showLoading = true}) async {
    if (_loadInProgress) {
      _refreshRequested = true;
      return;
    }
    _loadInProgress = true;
    if (mounted && showLoading) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      await ref.read(audioPageSettingsProvider.notifier).ready;
      await ref.read(availableStorageDevicesProvider.notifier).refresh();
      final devices =
          ref.read(availableStorageDevicesProvider).asData?.value ??
          const <StorageDevice>[];
      final drive =
          devices.where((device) => device.id == 'internal').firstOrNull ??
          devices.firstOrNull;
      if (drive == null) throw StateError('No storage drive is available');

      await ref.read(fileTypeCategoriesProvider.notifier).ready;
      final audioCategory = ref
          .read(fileTypeCategoriesProvider)
          .where((category) => category.name == 'Audio')
          .firstOrNull;
      final extensions =
          (audioCategory?.extensions ??
                  const ['.mp3', '.wav', '.ogg', '.m4a', '.flac', '.aac'])
              .map((extension) => extension.toLowerCase())
              .toSet();
      final repository = ref.read(audioPlayerRepositoryProvider);
      final AudioLibrarySnapshotRepository? snapshotRepository =
          repository is AudioLibrarySnapshotRepository
          ? repository as AudioLibrarySnapshotRepository
          : null;
      final storeErrors = <String>[];
      if (_tracks.isEmpty && snapshotRepository != null) {
        try {
          final cachedTracks = await snapshotRepository.loadAudioTracksSnapshot(
            driveId: drive.id,
            drivePath: drive.path,
          );
          if (cachedTracks != null) {
            final visibleCachedTracks = cachedTracks
                .where((track) {
                  final dot = track.title.lastIndexOf('.');
                  return dot > 0 &&
                      extensions.contains(
                        track.title.substring(dot).toLowerCase(),
                      );
                })
                .toList(growable: false);
            if (!mounted) return;
            setState(() {
              _drive = drive;
              _tracks = visibleCachedTracks;
              _loading = false;
              _error = null;
            });
          }
        } catch (error) {
          storeErrors.add('Could not load the audio cache: $error');
        }
      }
      final tracks = await repository.tracksInLibrary(
        drive.path,
        extensions: extensions,
      );
      if (snapshotRepository != null) {
        try {
          await snapshotRepository.saveAudioTracksSnapshot(
            driveId: drive.id,
            drivePath: drive.path,
            tracks: tracks,
          );
        } catch (error) {
          storeErrors.add('Could not update the audio cache: $error');
        }
      }
      List<String> recentPaths = const [];
      List<AudioPlaylist> playlists = const [];
      Map<String, AudioTrackLabel> labels = const {};
      try {
        await repository.synchronizeAudioLibrary(tracks);
      } catch (error) {
        storeErrors.add('Could not update audio labels: $error');
      }
      try {
        recentPaths = await repository.recentlyPlayedPaths();
      } catch (error) {
        storeErrors.add('Could not load playback history: $error');
      }
      try {
        playlists = await repository.listPlaylists();
      } catch (error) {
        storeErrors.add('Could not load playlists: $error');
      }
      try {
        labels = _normalizeLabels(await repository.audioTrackLabels());
      } catch (error) {
        storeErrors.add('Could not load audio labels: $error');
      }
      if (!mounted) return;
      setState(() {
        _drive = drive;
        _tracks = tracks;
        _recentPaths = recentPaths;
        _playlists = playlists;
        _labels = labels;
        _error = null;
        _loading = false;
      });
      _lastSuccessfulScan = DateTime.now();
      if (storeErrors.isNotEmpty) _showMessage(storeErrors.join('\n'));
    } catch (error) {
      if (!mounted) return;
      if (showLoading) {
        setState(() {
          _error = error;
          _loading = false;
        });
      } else {
        _showMessage('Could not refresh audio: $error');
      }
    } finally {
      _loadInProgress = false;
      if (_refreshRequested && mounted) {
        _refreshRequested = false;
        unawaited(_load(showLoading: false));
      }
    }
  }

  bool get _isSelectedAudioTab {
    final tabs = TabsManager.instance.tabs;
    final selectedIndex = TabsManager.instance.selectedIndex;
    return selectedIndex >= 0 &&
        selectedIndex < tabs.length &&
        tabs[selectedIndex].isAudioPage &&
        tabs[selectedIndex].sessionId == widget.sessionId;
  }

  void _onTabsChanged() {
    _scheduleAutomaticRefresh();
    if (_isSelectedAudioTab &&
        (_lastSuccessfulScan == null ||
            DateTime.now().difference(_lastSuccessfulScan!) >=
                _automaticRefreshInterval)) {
      unawaited(_load(showLoading: false));
    }
  }

  void _scheduleAutomaticRefresh() {
    _automaticRefreshTimer?.cancel();
    _automaticRefreshTimer = null;
    if (!_isSelectedAudioTab ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _automaticRefreshTimer = Timer.periodic(_automaticRefreshInterval, (_) {
      if (mounted && _isSelectedAudioTab) {
        unawaited(_load(showLoading: false));
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleAutomaticRefresh();
      if (_isSelectedAudioTab) unawaited(_load(showLoading: false));
    } else {
      _automaticRefreshTimer?.cancel();
      _automaticRefreshTimer = null;
    }
  }

  void _onFileChangeEvent(FileChangeEvent event) {
    final root = _drive?.path;
    if (!mounted) return;
    if (root == null) {
      if (_loadInProgress) _refreshRequested = true;
      return;
    }
    final normalizedRoot = _normalizeAbsolute(root);
    bool affectsAudioLibrary(String path) {
      final normalizedPath = _normalizeAbsolute(path);
      if (normalizedPath != normalizedRoot &&
          !normalizedPath.startsWith('$normalizedRoot/')) {
        return false;
      }
      final relativePath = normalizedPath == normalizedRoot
          ? ''
          : normalizedPath.substring(normalizedRoot.length + 1);
      return relativePath.isEmpty ||
          SharedStorageScanScope.shouldDescendIntoRelativePath(relativePath);
    }

    final isRelevant = event.changes.any((change) {
      for (final path in [
        change.path,
        change.oldPath,
        change.newPath,
        change.folderPath,
      ]) {
        if (path != null && affectsAudioLibrary(path)) return true;
      }
      return false;
    });
    if (!isRelevant) return;
    _fileChangeRefreshTimer?.cancel();
    _fileChangeRefreshTimer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) unawaited(_load(showLoading: false));
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    TabsManager.instance.removeListener(_onTabsChanged);
    unawaited(_fileChangeSubscription.cancel());
    unawaited(_audioLabelSubscription.cancel());
    _fileChangeRefreshTimer?.cancel();
    _automaticRefreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshRecentPaths() async {
    try {
      final paths = await ref
          .read(audioPlayerRepositoryProvider)
          .recentlyPlayedPaths();
      if (mounted) setState(() => _recentPaths = paths);
    } catch (error) {
      _showMessage('Could not load recently played audio: $error');
    }
  }

  Future<void> _clearRecentPaths() async {
    try {
      await ref.read(audioPlayerRepositoryProvider).clearRecentlyPlayed();
      if (mounted) setState(() => _recentPaths = const []);
    } catch (error) {
      _showMessage('Could not clear audio playback history: $error');
    }
  }

  Future<void> _refreshPlaylists() async {
    try {
      final playlists = await ref
          .read(audioPlayerRepositoryProvider)
          .listPlaylists();
      if (mounted) setState(() => _playlists = playlists);
    } catch (error) {
      _showMessage('Could not load audio playlists: $error');
    }
  }

  bool handleWillPop() {
    if (_selectionMode) {
      _exitSelection();
      return true;
    }
    if (ref.read(fileSearchProvider(widget.sessionId)).isOpen) {
      ref.read(fileSearchProvider(widget.sessionId).notifier).close();
      return true;
    }
    if (_openedPlaylist != null) {
      setState(() => _openedPlaylist = null);
      return true;
    }
    if (_secondaryPage != null) {
      setState(() => _secondaryPage = null);
      return true;
    }
    if (_relativeFolder.isNotEmpty &&
        ref.read(audioPageSettingsProvider).viewMode == 'folders') {
      _navigateUp();
      return true;
    }
    return false;
  }

  void _navigateUp() {
    if (_relativeFolder.isEmpty) return;
    final slash = _relativeFolder.lastIndexOf('/');
    setState(() {
      _relativeFolder = slash < 0 ? '' : _relativeFolder.substring(0, slash);
    });
  }

  Future<void> _openFolder(String folder) async {
    final settings = ref.read(audioPageSettingsProvider);
    if (settings.viewMode != 'folders') {
      try {
        await ref
            .read(audioPageSettingsProvider.notifier)
            .update(settings.copyWith(viewMode: 'folders'));
      } catch (error) {
        _showMessage('Could not switch to folder view: $error');
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _selectionMode = false;
      _selectedPaths.clear();
      _relativeFolder = folder;
      _secondaryPage = null;
    });
  }

  String _normalizeRelative(String path) {
    final root = _drive?.path;
    if (root == null) return '';
    var relative = path;
    if (relative.startsWith(root)) {
      relative = relative.substring(root.length);
    }
    return relative.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '');
  }

  String _parentRelative(String filePath) {
    final slash = filePath.lastIndexOf('/');
    return slash < 0 ? '' : filePath.substring(0, slash);
  }

  String _displayTitle(AudioTrack track, AudioPageSettings settings) {
    final title = displayFileName(
      track.title,
      showExtension: settings.showFileExtension,
      isDirectory: false,
    );
    if (settings.scrollLongNames ||
        title.length <= settings.nameCharacterLimit) {
      return title;
    }
    return '${title.substring(0, settings.nameCharacterLimit)}…';
  }

  List<AudioTrack> _visibleTracks(
    AudioPageSettings settings,
    AppSettings appSettings,
  ) {
    final tracks = _tracks.where((track) {
      if (settings.recognizeNomedia && track.isInsideNomedia) return false;
      if (appSettings.hideAndroidFoldersInCategoryPages &&
          SharedStorageScanScope.isInsideAndroidFolder(
            _normalizeRelative(track.path),
          )) {
        return false;
      }
      return FileVisibility.shouldShow(
        path: track.path,
        isDirectory: false,
        showHiddenFiles: settings.showHiddenFiles,
        blacklistedPaths: appSettings.blacklistedPaths,
        whitelistedPaths: appSettings.whitelistedPaths,
      );
    }).toList();
    int compare(AudioTrack left, AudioTrack right) {
      final comparison = switch (settings.sortField) {
        'date' => left.modifiedMilliseconds.compareTo(
          right.modifiedMilliseconds,
        ),
        'size' => left.size.compareTo(right.size),
        _ => compareStorageNames(left.title, right.title),
      };
      final stable = comparison == 0
          ? compareStorageNames(left.title, right.title)
          : comparison;
      return settings.sortAscending ? stable : -stable;
    }

    tracks.sort(compare);
    return tracks;
  }

  List<AudioTrack> _tracksForCurrentFolder(List<AudioTrack> tracks) => tracks
      .where(
        (track) =>
            _parentRelative(_normalizeRelative(track.path)) == _relativeFolder,
      )
      .toList();

  Future<void> _openTrack(
    AudioTrack track, {
    required List<AudioTrack> queue,
    bool forceQueue = false,
  }) async {
    if (queue.isEmpty) return;
    final index = queue.indexWhere((item) => item.path == track.path);
    if (index < 0) return;
    openAudioFile(
      ref,
      path: track.path,
      queuePaths: queue.map((item) => item.path).toList(),
      initialMode: forceQueue ? AudioPlayMode.folder : null,
    );
  }

  void _openSearch(AudioPageSettings settings) {
    final drive = _drive;
    if (drive == null) return;
    final folderPath = settings.viewMode == 'folders' ? _relativeFolder : '';
    ref
        .read(fileSearchProvider(widget.sessionId).notifier)
        .open(
          SearchScope.forLocation(
            driveId: drive.id,
            relativePath: folderPath,
            driveName: drive.name,
            folderName: folderPath.isEmpty
                ? drive.name
                : folderPath.split('/').last,
            category: SearchCategory.audio,
          ),
          onResultSelected: _onSearchResultSelected,
        );
  }

  Future<void> _onSearchResultSelected(SearchResult result) async {
    final drive = _drive;
    if (drive == null) return;
    if (result.isDirectory) {
      final path = _normalizeAbsolute(result.path);
      final root = _normalizeAbsolute(drive.path);
      if (path == root || path.startsWith('$root/')) {
        final relative = path == root ? '' : path.substring(root.length + 1);
        setState(() {
          _openedPlaylist = null;
        });
        await _openFolder(relative);
      }
      return;
    }
    final visible = _visibleTracks(
      ref.read(audioPageSettingsProvider),
      ref.read(appSettingsProvider),
    );
    final track = visible.where((item) => item.path == result.path).firstOrNull;
    if (track == null) return;
    final queue = visible
        .where(
          (item) =>
              _parentRelative(_normalizeRelative(item.path)) ==
              _parentRelative(_normalizeRelative(track.path)),
        )
        .toList();
    await _openTrack(track, queue: queue);
  }

  String _normalizeAbsolute(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

  Map<String, AudioTrackLabel> _normalizeLabels(
    Map<String, AudioTrackLabel> labels,
  ) => {
    for (final entry in labels.entries)
      _normalizeAbsolute(entry.key): entry.value,
  };

  Map<String, ({int audioFiles, int totalBytes})> _folderStatistics(
    List<AudioTrack> tracks,
  ) {
    final statistics = <String, ({int audioFiles, int totalBytes})>{};
    for (final track in tracks) {
      var folder = _parentRelative(_normalizeRelative(track.path));
      while (folder.isNotEmpty) {
        final current = statistics[folder] ?? (audioFiles: 0, totalBytes: 0);
        statistics[folder] = (
          audioFiles: current.audioFiles + 1,
          totalBytes: current.totalBytes + track.size,
        );
        folder = _parentRelative(folder);
      }
    }
    return statistics;
  }

  Future<void> _createPlaylist(List<AudioTrack> tracks) async {
    if (tracks.isEmpty) {
      _showMessage('There are no audio tracks to add to a playlist.');
      return;
    }
    final nameController = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('New audio playlist'),
        content: TextField(
          controller: nameController,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Playlist name'),
          onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(nameController.text),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    nameController.dispose();
    final trimmedName = name?.trim();
    if (trimmedName == null || trimmedName.isEmpty || !mounted) return;
    if (_playlists.any(
      (playlist) =>
          playlist.name.trim().toLowerCase() == trimmedName.toLowerCase(),
    )) {
      _showMessage('A playlist with that name already exists.');
      return;
    }
    try {
      final playlist = AudioPlaylist(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        name: trimmedName,
        trackPaths: tracks.map((track) => track.path).toList(),
      );
      await ref.read(audioPlayerRepositoryProvider).savePlaylist(playlist);
      if (!mounted) return;
      setState(() {
        _playlists = [..._playlists, playlist];
        _secondaryPage = 'playlists';
      });
    } catch (error) {
      _showMessage('Could not create the audio playlist: $error');
    }
  }

  Future<void> _renamePlaylist(AudioPlaylist playlist) async {
    final name = await showNameEntryDialog(
      context,
      title: 'Rename playlist',
      initialName: playlist.name,
      fieldLabel: 'Playlist name',
      actionLabel: 'Save',
      textCapitalization: TextCapitalization.sentences,
    );
    final trimmedName = name?.trim();
    if (trimmedName == null || trimmedName.isEmpty || !mounted) return;
    if (_playlists.any(
      (item) =>
          item.id != playlist.id &&
          item.name.trim().toLowerCase() == trimmedName.toLowerCase(),
    )) {
      _showMessage('A playlist with that name already exists.');
      return;
    }
    await _savePlaylistChanges(
      AudioPlaylist(
        id: playlist.id,
        name: trimmedName,
        trackPaths: playlist.trackPaths,
      ),
    );
  }

  Future<void> _addTracksToPlaylist(AudioPlaylist playlist) async {
    final settings = ref.read(audioPageSettingsProvider);
    final tracks = _visibleTracks(settings, ref.read(appSettingsProvider));
    final drive = _drive;
    if (drive == null) {
      _showMessage('Storage is not available to browse audio files.');
      return;
    }
    final selected = await showDialog<List<AudioTrack>>(
      context: context,
      builder: (dialogContext) => _AudioTrackPicker(
        tracks: tracks,
        drivePath: drive.path,
        driveName: drive.name,
        existingPaths: playlist.trackPaths.toSet(),
      ),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    final existing = playlist.trackPaths.toSet();
    await _savePlaylistChanges(
      AudioPlaylist(
        id: playlist.id,
        name: playlist.name,
        trackPaths: [
          ...playlist.trackPaths,
          for (final track in selected)
            if (existing.add(track.path)) track.path,
        ],
      ),
    );
  }

  Future<void> _removePlaylistTrack(AudioPlaylist playlist, String path) async {
    await _savePlaylistChanges(
      AudioPlaylist(
        id: playlist.id,
        name: playlist.name,
        trackPaths: playlist.trackPaths.where((item) => item != path).toList(),
      ),
    );
  }

  Future<void> _movePlaylistTrack(
    AudioPlaylist playlist,
    String path,
    int offset,
  ) async {
    final paths = List<String>.of(playlist.trackPaths);
    final index = paths.indexOf(path);
    final targetIndex = index + offset;
    if (index < 0 || targetIndex < 0 || targetIndex >= paths.length) return;
    final movedPath = paths.removeAt(index);
    paths.insert(targetIndex, movedPath);
    await _savePlaylistChanges(
      AudioPlaylist(id: playlist.id, name: playlist.name, trackPaths: paths),
    );
  }

  Future<void> _savePlaylistChanges(AudioPlaylist updated) async {
    try {
      await ref.read(audioPlayerRepositoryProvider).savePlaylist(updated);
      if (!mounted) return;
      setState(() {
        _playlists = [
          for (final playlist in _playlists)
            if (playlist.id == updated.id) updated else playlist,
        ];
        if (_openedPlaylist?.id == updated.id) _openedPlaylist = updated;
      });
    } catch (error) {
      _showMessage('Could not update the audio playlist: $error');
    }
  }

  Future<void> _deletePlaylist(AudioPlaylist playlist) async {
    try {
      await ref.read(audioPlayerRepositoryProvider).deletePlaylist(playlist.id);
      if (!mounted) return;
      setState(() {
        _playlists = _playlists
            .where((item) => item.id != playlist.id)
            .toList();
        if (_openedPlaylist?.id == playlist.id) _openedPlaylist = null;
      });
    } catch (error) {
      _showMessage('Could not delete the audio playlist: $error');
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _fileSelectionKey(String path) => 'file:$path';

  String _folderSelectionKey(String relativePath) => 'folder:$relativePath';

  List<_AudioSelectionTarget> _selectedItems() => [
    for (final selected in _selectedPaths)
      if (selected.startsWith('file:'))
        _AudioSelectionTarget(
          path: selected.substring('file:'.length),
          isDirectory: false,
        )
      else if (selected.startsWith('folder:'))
        _AudioSelectionTarget(
          path: _joinPath(
            _drive?.path ?? '',
            selected.substring('folder:'.length),
          ),
          isDirectory: true,
        ),
  ];

  String _joinPath(String parent, String child) {
    if (child.isEmpty) return parent;
    final normalizedParent = parent.replaceAll('\\', '/');
    final normalizedChild = child.replaceAll('\\', '/');
    return '${normalizedParent.replaceFirst(RegExp(r'/+$'), '')}/'
        '${normalizedChild.replaceFirst(RegExp(r'^/+'), '')}';
  }

  List<String> _currentSelectableKeys() {
    final settings = ref.read(audioPageSettingsProvider);
    final tracks = _visibleTracks(settings, ref.read(appSettingsProvider));
    if (_openedPlaylist != null) {
      final byPath = {for (final track in tracks) track.path: track};
      return _openedPlaylist!.trackPaths
          .where(byPath.containsKey)
          .map(_fileSelectionKey)
          .toList();
    }
    if (_secondaryPage == 'lastPlayed') {
      final byPath = {for (final track in tracks) track.path: track};
      return _recentPaths
          .where(byPath.containsKey)
          .map(_fileSelectionKey)
          .toList();
    }
    if (settings.viewMode == 'files') {
      return tracks.map((track) => _fileSelectionKey(track.path)).toList();
    }
    if (settings.viewMode == 'allFolders') {
      final folders = <String>{};
      for (final track in tracks) {
        final folder = _parentRelative(_normalizeRelative(track.path));
        if (folder.isNotEmpty) folders.add(folder);
      }
      return [
        for (final folder in folders) _folderSelectionKey(folder),
        for (final track in tracks)
          if (_parentRelative(_normalizeRelative(track.path)).isEmpty)
            _fileSelectionKey(track.path),
      ];
    }
    final directTracks = _tracksForCurrentFolder(tracks);
    final folders = <String>{};
    for (final track in tracks) {
      final relativeFolder = _parentRelative(_normalizeRelative(track.path));
      if (relativeFolder == _relativeFolder ||
          !relativeFolder.startsWith(
            _relativeFolder.isEmpty ? '' : '$_relativeFolder/',
          )) {
        continue;
      }
      final remainder = _relativeFolder.isEmpty
          ? relativeFolder
          : relativeFolder.substring(_relativeFolder.length + 1);
      final nextFolder = remainder.split('/').first;
      if (nextFolder.isNotEmpty) {
        folders.add(
          _relativeFolder.isEmpty ? nextFolder : '$_relativeFolder/$nextFolder',
        );
      }
    }
    return [
      for (final folder in folders) _folderSelectionKey(folder),
      for (final track in directTracks) _fileSelectionKey(track.path),
    ];
  }

  void _beginSelection(String key) {
    setState(() {
      _selectionMode = true;
      _selectedPaths.add(key);
    });
  }

  void _toggleSelection(String key) {
    setState(() {
      if (!_selectedPaths.add(key)) _selectedPaths.remove(key);
      if (_selectedPaths.isEmpty) _selectionMode = false;
    });
  }

  void _selectAll() {
    final keys = _currentSelectableKeys();
    if (keys.isEmpty) {
      _showMessage('There are no audio items to select.');
      return;
    }
    setState(() {
      _selectionMode = true;
      _selectedPaths
        ..clear()
        ..addAll(keys);
    });
  }

  void _exitSelection() {
    if (!_selectionMode && _selectedPaths.isEmpty) return;
    setState(() {
      _selectionMode = false;
      _selectedPaths.clear();
    });
  }

  AudioTrackLabel _labelForPath(String path) {
    final root = _normalizeAbsolute(_drive?.path ?? '');
    var candidate = _normalizeAbsolute(path);
    while (candidate.isNotEmpty) {
      final label = _labels[candidate];
      if (label != null) return label;
      if (candidate == root) break;
      final separator = candidate.lastIndexOf('/');
      if (separator < root.length) break;
      candidate = candidate.substring(0, separator);
    }
    return AudioTrackLabel.none;
  }

  Color _labelColor(String path, ThemeData theme) =>
      audioLabelColorForLabel(label: _labelForPath(path), theme: theme);

  Color _folderLabelColor(String relativePath, ThemeData theme) {
    final folderPath = _normalizeAbsolute(
      _joinPath(_drive?.path ?? '', relativePath),
    );
    final prefix = '$folderPath/';
    final labels = _tracks
        .where((track) => _normalizeAbsolute(track.path).startsWith(prefix))
        .map((track) => _labelForPath(track.path))
        .toList();
    final otherLabels = labels
        .where((item) => item != AudioTrackLabel.newAudio)
        .toList();
    final label = labels.contains(AudioTrackLabel.lastPlayed)
        ? AudioTrackLabel.lastPlayed
        : labels.contains(AudioTrackLabel.inProgress)
        ? AudioTrackLabel.inProgress
        : otherLabels.isNotEmpty &&
              otherLabels.every((item) => item == AudioTrackLabel.finished)
        ? AudioTrackLabel.finished
        : AudioTrackLabel.none;
    return audioLabelColorForLabel(label: label, theme: theme);
  }

  Future<void> _handleSelectionAction(String action) async {
    switch (action) {
      case 'compare':
        final targets = _selectedItems();
        if (targets.length != 2) {
          _showMessage('One or more selected items are no longer available.');
          return;
        }
        if (targets[0].isDirectory != targets[1].isDirectory) {
          _showMessage('Select two files or two folders.');
          return;
        }
        TabsManager.instance.openComparerTab(
          left: targets[0].isDirectory
              ? ComparerSource.folder(targets[0].path)
              : ComparerSource.file(targets[0].path),
          right: targets[1].isDirectory
              ? ComparerSource.folder(targets[1].path)
              : ComparerSource.file(targets[1].path),
        );
        return;
      case 'select':
        if (_currentSelectableKeys().isEmpty) {
          _showMessage('There are no audio items to select.');
        } else {
          setState(() {
            _selectionMode = true;
            _selectedPaths.clear();
          });
        }
        return;
      case 'selectAll':
        _selectAll();
        return;
      case 'rename':
        await _renameSelected();
        return;
      case 'delete':
        await _deleteSelected();
        return;
      case 'copy':
        await _copySelected();
        return;
      case 'paste':
        await _pastePending();
        return;
      case 'properties':
        await _showSelectedProperties();
        return;
      case 'label':
        await _labelSelected();
        return;
      case 'clear':
        _exitSelection();
        return;
    }
  }

  Future<bool> _confirmFolderAction(String path, String action) async {
    try {
      final properties = await ref
          .read(fileOperationsRepositoryProvider)
          .getProperties(path);
      if (!mounted) return false;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(
            '${action[0].toUpperCase()}${action.substring(1)} folder',
          ),
          content: Text(
            'This $action affects the entire folder, including hidden and '
            'non-audio items that are not shown on this page. It contains '
            '${properties.folderCount} folders, ${properties.fileCount} files, '
            'and ${properties.otherItemCount} other items.',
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
      return confirmed == true;
    } catch (error) {
      _showMessage('Could not inspect folder: $error');
      return false;
    }
  }

  Future<void> _renameSelected() async {
    final targets = _selectedItems();
    if (targets.isEmpty) {
      _showMessage('No selected audio items are available to rename.');
      return;
    }
    for (final target in targets.where((item) => item.isDirectory)) {
      if (!await _confirmFolderAction(target.path, 'rename')) return;
    }
    if (!mounted) return;
    final singleItem = targets.length == 1;
    final input = await showNameEntryDialog(
      context,
      title: singleItem ? 'Rename' : 'Batch rename',
      initialName: singleItem ? _basename(targets.single.path) : '',
      extensionNote: singleItem
          ? ''
          : 'An increasing number is added to each name.',
      fieldLabel: singleItem ? 'Name' : 'Name prefix',
      actionLabel: 'Rename',
      textCapitalization: TextCapitalization.sentences,
    );
    final name = input?.trim();
    if (name == null || name.isEmpty) return;
    var succeeded = 0;
    Object? failure;
    final changes = <FileChange>[];
    for (var index = 0; index < targets.length; index++) {
      final target = targets[index];
      final oldName = _basename(target.path);
      final dot = oldName.lastIndexOf('.');
      final extension = target.isDirectory || dot <= 0
          ? ''
          : oldName.substring(dot);
      final newName = targets.length == 1
          ? name
          : '$name (${index + 1})$extension';
      try {
        final newPath = await ref
            .read(fileOperationsRepositoryProvider)
            .renamePath(target.path, newName);
        changes.add(
          FileChange(
            kind: FileChangeKind.renamed,
            oldPath: target.path,
            newPath: newPath,
          ),
        );
        succeeded++;
        await ref
            .read(audioPlayerRepositoryProvider)
            .moveAudioPathReferences(target.path, newPath);
      } catch (error) {
        failure ??= error;
      }
    }
    FileChangeNotifier.instance.publish(changes);
    _exitSelection();
    _showMessage(
      succeeded > 0
          ? '$succeeded item(s) renamed${failure == null ? '' : '; some failed: $failure'}'
          : 'Rename failed: $failure',
    );
  }

  String _basename(String path) =>
      path
          .replaceAll('\\', '/')
          .split('/')
          .where((part) => part.isNotEmpty)
          .lastOrNull ??
      path;

  Future<void> _deleteSelected() async {
    final targets = _selectedItems();
    if (targets.isEmpty) {
      _showMessage('No selected audio items are available to delete.');
      return;
    }
    for (final target in targets.where((item) => item.isDirectory)) {
      if (!await _confirmFolderAction(target.path, 'delete')) return;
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
    if (confirmed != true) return;
    var succeeded = 0;
    Object? failure;
    final changes = <FileChange>[];
    for (final target in targets) {
      try {
        await ref
            .read(fileOperationsRepositoryProvider)
            .deletePath(target.path);
        changes.add(
          FileChange(kind: FileChangeKind.deleted, path: target.path),
        );
        succeeded++;
        await ref
            .read(audioPlayerRepositoryProvider)
            .removeAudioPathReferences(
              target.path,
              recursive: target.isDirectory,
            );
      } catch (error) {
        failure ??= error;
      }
    }
    FileChangeNotifier.instance.publish(changes);
    _exitSelection();
    _showMessage(
      succeeded > 0
          ? '$succeeded item(s) deleted${failure == null ? '' : '; some failed: $failure'}'
          : 'Delete failed: $failure',
    );
  }

  Future<void> _copySelected() async {
    final targets = _selectedItems();
    if (targets.isEmpty) {
      _showMessage('No selected audio items are available to copy.');
      return;
    }
    for (final target in targets.where((item) => item.isDirectory)) {
      if (!await _confirmFolderAction(target.path, 'copy')) return;
    }
    setState(() {
      _pendingCopyPaths = targets.map((item) => item.path).toList();
    });
    _exitSelection();
    _showMessage(
      '${targets.length} item(s) ready to copy. Navigate to a folder and choose Paste.',
    );
  }

  Future<String?> _copyConflictChoice(String path) => showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('An item with this name exists'),
      content: Text(_basename(path)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'skip'),
          child: const Text('Skip'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'rename'),
          child: const Text('Keep both'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, 'cancel'),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, 'replace'),
          child: const Text('Replace'),
        ),
      ],
    ),
  );

  Future<void> _pastePending() async {
    if (_pendingCopyPaths.isEmpty) {
      _showMessage('There are no copied audio items to paste.');
      return;
    }
    final settings = ref.read(audioPageSettingsProvider);
    final destination = _joinPath(
      _drive?.path ?? '',
      settings.viewMode == 'folders' ? _relativeFolder : '',
    );
    var copied = 0;
    var skipped = 0;
    Object? failure;
    final changes = <FileChange>[];
    for (final sourcePath in _pendingCopyPaths) {
      var targetName = _basename(sourcePath);
      var targetPath = _joinPath(destination, targetName);
      if (_normalizeAbsolute(targetPath) == _normalizeAbsolute(sourcePath)) {
        skipped++;
        continue;
      }
      var replaceExisting = false;
      try {
        if (await ref
            .read(fileOperationsRepositoryProvider)
            .pathExists(targetPath)) {
          final choice = await _copyConflictChoice(targetPath);
          if (choice == null || choice == 'cancel') break;
          if (choice == 'skip') {
            skipped++;
            continue;
          }
          if (choice == 'replace') {
            replaceExisting = true;
          } else {
            final dot = targetName.lastIndexOf('.');
            final stem = dot <= 0 ? targetName : targetName.substring(0, dot);
            final extension = dot <= 0 ? '' : targetName.substring(dot);
            var suffix = 1;
            do {
              targetName = '$stem (copy $suffix)$extension';
              suffix++;
              targetPath = _joinPath(destination, targetName);
            } while (await ref
                .read(fileOperationsRepositoryProvider)
                .pathExists(targetPath));
          }
        }
        await ref
            .read(fileOperationsRepositoryProvider)
            .copyPath(
              sourcePath: sourcePath,
              destinationDirectory: destination,
              targetName: targetName,
              replaceExisting: replaceExisting,
            );
        changes.add(FileChange(kind: FileChangeKind.created, path: targetPath));
        copied++;
      } catch (error) {
        failure ??= error;
      }
    }
    FileChangeNotifier.instance.publish(changes);
    setState(() => _pendingCopyPaths = const []);
    _showMessage(
      '$copied item(s) copied${skipped > 0 ? ', $skipped skipped' : ''}'
      '${failure == null ? '' : '; some failed: $failure'}',
    );
  }

  Future<void> _showSelectedProperties() async {
    final targets = _selectedItems();
    if (targets.isEmpty) {
      _showMessage('No selected audio items are available for properties.');
      return;
    }
    for (final target in targets) {
      try {
        final properties = await ref
            .read(fileOperationsRepositoryProvider)
            .getProperties(target.path);
        if (!mounted) return;
        final details = <String>[
          'Name: ${_basename(target.path)}',
          'Path: ${target.path}',
          if (properties.isDirectory) 'Files: ${properties.fileCount}',
          if (properties.isDirectory) 'Folders: ${properties.folderCount}',
          if (properties.otherItemCount > 0)
            'Other items: ${properties.otherItemCount}',
          'Size: ${formatBytes(properties.totalBytes)}',
          if (properties.modified != null)
            'Modified: ${properties.modified!.toLocal()}',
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
      } catch (error) {
        _showMessage('Could not read properties: $error');
      }
    }
  }

  Future<void> _labelSelected() async {
    final targets = _selectedItems();
    if (targets.isEmpty) {
      _showMessage('No selected audio items are available to label.');
      return;
    }
    final availableLabels = AudioTrackLabel.values
        .where(
          (label) => targets.length == 1 || label != AudioTrackLabel.lastPlayed,
        )
        .toList(growable: false);
    final label = await showModalBottomSheet<AudioTrackLabel>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in availableLabels)
              ListTile(
                title: Text(option.title),
                onTap: () => Navigator.pop(sheetContext, option),
              ),
          ],
        ),
      ),
    );
    if (label == null) return;
    final candidatePaths = <String>{};
    for (final target in targets) {
      if (!target.isDirectory) {
        candidatePaths.add(_normalizeAbsolute(target.path));
        continue;
      }
      final prefix = '${_normalizeAbsolute(target.path)}/';
      candidatePaths.addAll(
        _tracks
            .map((track) => _normalizeAbsolute(track.path))
            .where((path) => path.startsWith(prefix)),
      );
    }
    if (candidatePaths.isEmpty) {
      _showMessage('The selected folder contains no audio tracks.');
      return;
    }
    final repository = ref.read(audioPlayerRepositoryProvider);
    final previousLabels = _labels;
    try {
      final List<String> paths;
      if (label == AudioTrackLabel.lastPlayed) {
        if (targets.single.isDirectory) {
          final recentPaths = await repository.recentlyPlayedPaths();
          final normalizedRecent = recentPaths.map(_normalizeAbsolute).toList();
          final mostRecent = normalizedRecent
              .where(candidatePaths.contains)
              .firstOrNull;
          if (mostRecent == null) {
            _showMessage('The selected folder has no played audio track.');
            return;
          }
          paths = [mostRecent];
        } else {
          paths = candidatePaths.toList(growable: false);
        }
      } else {
        paths = candidatePaths.toList(growable: false);
      }
      final optimisticLabels = Map<String, AudioTrackLabel>.from(_labels)
        ..addEntries(
          paths.map((path) => MapEntry(_normalizeAbsolute(path), label)),
        );
      if (label == AudioTrackLabel.lastPlayed) {
        for (final entry in optimisticLabels.entries.toList()) {
          if (entry.value == AudioTrackLabel.lastPlayed &&
              !paths.contains(entry.key)) {
            optimisticLabels[entry.key] = AudioTrackLabel.inProgress;
          }
        }
      }
      if (mounted) setState(() => _labels = optimisticLabels);
      await repository.setAudioTrackLabel(paths, label);
      final labels = _normalizeLabels(
        await ref.read(audioPlayerRepositoryProvider).audioTrackLabels(),
      );
      if (!mounted) return;
      setState(() {
        _labels = labels;
        _selectionMode = false;
        _selectedPaths.clear();
      });
      _showMessage('Applied "${label.title}" to ${targets.length} item(s).');
    } catch (error) {
      if (mounted) setState(() => _labels = previousLabels);
      _showMessage('Could not update audio labels: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final settings = ref.watch(audioPageSettingsProvider);
    final appSettings = ref.watch(appSettingsProvider);
    final theme = Theme.of(context);
    final settingsPanelOpen = ref.watch(settingsPanelProvider);
    final searchOpen = ref.watch(fileSearchProvider(widget.sessionId)).isOpen;
    final canNavigateUp =
        _relativeFolder.isNotEmpty && settings.viewMode == 'folders';
    final isSubPage =
        _secondaryPage != null || _openedPlaylist != null || searchOpen;
    final title = _selectionMode
        ? '${_selectedPaths.length} selected'
        : _openedPlaylist?.name ??
              switch (_secondaryPage) {
                'settings' => 'Audio settings',
                'lastPlayed' => 'Last played',
                'playlists' => 'Playlists',
                _ =>
                  settings.viewMode != 'folders' || _relativeFolder.isEmpty
                      ? 'Audio'
                      : _relativeFolder.split('/').last,
              };
    final visibleTracks = _visibleTracks(settings, appSettings);

    return Scaffold(
      backgroundColor: theme.colorScheme.surface,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(kToolbarHeight * 0.8),
        child: Material(
          color: theme.colorScheme.surface,
          child: SizedBox(
            height: kToolbarHeight * 0.8,
            child: Row(
              children: [
                _iconButton(
                  tooltip: _selectionMode
                      ? 'Exit selection mode'
                      : settingsPanelOpen
                      ? 'Close settings panel'
                      : isSubPage
                      ? 'Back to Audio'
                      : canNavigateUp
                      ? 'Go up one folder'
                      : 'Open settings panel',
                  icon: _selectionMode
                      ? Icons.arrow_back
                      : settingsPanelOpen
                      ? Icons.close
                      : isSubPage || canNavigateUp
                      ? Icons.arrow_back
                      : Icons.menu,
                  onPressed: () {
                    if (_selectionMode) {
                      _exitSelection();
                    } else if (settingsPanelOpen) {
                      ref.read(settingsPanelProvider.notifier).close();
                    } else if (searchOpen) {
                      ref
                          .read(fileSearchProvider(widget.sessionId).notifier)
                          .close();
                    } else if (_openedPlaylist != null) {
                      setState(() => _openedPlaylist = null);
                    } else if (_secondaryPage != null) {
                      setState(() => _secondaryPage = null);
                    } else if (canNavigateUp) {
                      _navigateUp();
                    } else {
                      ref.read(settingsPanelProvider.notifier).toggle();
                    }
                  },
                  iconSize: 25,
                ),
                Expanded(
                  child: Text(
                    searchOpen ? 'Search Audio' : title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 19),
                  ),
                ),
                if (_selectionMode)
                  PopupMenuButton<String>(
                    tooltip: 'Selection actions',
                    onSelected: (action) =>
                        unawaited(_handleSelectionAction(action)),
                    itemBuilder: (context) => [
                      const PopupMenuItem(
                        value: 'selectAll',
                        child: Text('Select all'),
                      ),
                      if (_selectedPaths.length == 2)
                        const PopupMenuItem(
                          value: 'compare',
                          child: Text('Compare'),
                        ),
                      PopupMenuItem(
                        value: 'rename',
                        enabled: _selectedPaths.isNotEmpty,
                        child: const Text('Rename'),
                      ),
                      PopupMenuItem(
                        value: 'delete',
                        enabled: _selectedPaths.isNotEmpty,
                        child: const Text('Delete'),
                      ),
                      PopupMenuItem(
                        value: 'copy',
                        enabled: _selectedPaths.isNotEmpty,
                        child: const Text('Copy'),
                      ),
                      PopupMenuItem(
                        value: 'paste',
                        enabled: _pendingCopyPaths.isNotEmpty,
                        child: const Text('Paste'),
                      ),
                      PopupMenuItem(
                        value: 'properties',
                        enabled: _selectedPaths.isNotEmpty,
                        child: const Text('Properties'),
                      ),
                      PopupMenuItem(
                        value: 'label',
                        enabled: _selectedPaths.isNotEmpty,
                        child: const Text('Label'),
                      ),
                      const PopupMenuItem(
                        value: 'clear',
                        child: Text('Clear selection'),
                      ),
                    ],
                    child: const SizedBox(
                      width: 38,
                      height: 38,
                      child: Icon(Icons.more_vert, size: 27),
                    ),
                  )
                else if (!isSubPage && _secondaryPage == null) ...[
                  _iconButton(
                    tooltip: 'Last played',
                    icon: Icons.history,
                    onPressed: () {
                      unawaited(_refreshRecentPaths());
                      setState(() => _secondaryPage = 'lastPlayed');
                    },
                  ),
                  _iconButton(
                    tooltip: 'Playlists',
                    icon: Icons.queue_music,
                    onPressed: () {
                      unawaited(_refreshPlaylists());
                      setState(() => _secondaryPage = 'playlists');
                    },
                  ),
                  _iconButton(
                    tooltip: 'Search audio',
                    icon: Icons.search,
                    onPressed: () => _openSearch(settings),
                  ),
                  _iconButton(
                    tooltip: 'Audio settings',
                    icon: Icons.tune,
                    onPressed: () =>
                        setState(() => _secondaryPage = 'settings'),
                  ),
                  _iconButton(
                    tooltip: 'Refresh',
                    icon: Icons.refresh,
                    onPressed: _loading
                        ? null
                        : () => unawaited(_load(showLoading: false)),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Audio actions',
                    onSelected: (action) =>
                        unawaited(_handleSelectionAction(action)),
                    itemBuilder: (context) => [
                      const PopupMenuItem(
                        value: 'select',
                        child: Text('Select'),
                      ),
                      const PopupMenuItem(
                        value: 'selectAll',
                        child: Text('Select all'),
                      ),
                      PopupMenuItem(
                        value: 'paste',
                        enabled: _pendingCopyPaths.isNotEmpty,
                        child: const Text('Paste'),
                      ),
                    ],
                    child: const SizedBox(
                      width: 38,
                      height: 38,
                      child: Icon(Icons.more_vert, size: 27),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? _buildError()
          : _secondaryPage == 'settings'
          ? const AudioSettingsPage()
          : _secondaryPage == 'lastPlayed'
          ? _buildLastPlayed(visibleTracks, settings)
          : _openedPlaylist != null
          ? _buildPlaylistTracks(_openedPlaylist!, visibleTracks, settings)
          : _secondaryPage == 'playlists'
          ? _buildPlaylists(visibleTracks)
          : _buildLibrary(visibleTracks, settings),
    );
  }

  Widget _iconButton({
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    double iconSize = 23,
  }) => SizedBox(
    width: 38,
    height: 38,
    child: IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, size: iconSize),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
    ),
  );

  Widget _buildError() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('Could not load audio: $_error'),
          TextButton.icon(
            onPressed: _load,
            icon: const Icon(Icons.refresh),
            label: const Text('Try again'),
          ),
        ],
      ),
    ),
  );

  Widget _buildLibrary(List<AudioTrack> tracks, AudioPageSettings settings) {
    if (settings.viewMode == 'files') {
      return _buildTrackList(
        tracks,
        tracks,
        settings,
        showFolder: true,
        allowSelection: true,
      );
    }
    final folderStatistics = _folderStatistics(tracks);
    if (settings.viewMode == 'allFolders') {
      final folders = <String>{};
      for (final track in tracks) {
        final folder = _parentRelative(_normalizeRelative(track.path));
        if (folder.isNotEmpty) folders.add(folder);
      }
      final sortedFolders = folders.toList()..sort(compareStorageNames);
      if (sortedFolders.isEmpty && tracks.isEmpty) {
        return const Center(child: Text('No audio found'));
      }
      return ListView(
        children: [
          for (final folder in sortedFolders)
            _folderTile(
              folder,
              settings: settings,
              statistics: folderStatistics[folder],
              showPath: true,
            ),
          for (final track in tracks.where(
            (item) => _parentRelative(_normalizeRelative(item.path)).isEmpty,
          ))
            _trackTile(
              track,
              settings,
              queue: tracks
                  .where(
                    (item) =>
                        _parentRelative(_normalizeRelative(item.path)).isEmpty,
                  )
                  .toList(),
              showFolder: false,
              allowSelection: true,
            ),
        ],
      );
    }

    final directTracks = _tracksForCurrentFolder(tracks);
    final folders = <String>{};
    for (final track in tracks) {
      final relativeFolder = _parentRelative(_normalizeRelative(track.path));
      if (relativeFolder == _relativeFolder) continue;
      if (relativeFolder.startsWith(
        _relativeFolder.isEmpty ? '' : '$_relativeFolder/',
      )) {
        final remainder = _relativeFolder.isEmpty
            ? relativeFolder
            : relativeFolder.substring(_relativeFolder.length + 1);
        final nextFolder = remainder.split('/').first;
        if (nextFolder.isNotEmpty) {
          folders.add(
            _relativeFolder.isEmpty
                ? nextFolder
                : '$_relativeFolder/$nextFolder',
          );
        }
      }
    }
    final sortedFolders = folders.toList()
      ..sort(
        (left, right) =>
            compareStorageNames(left.split('/').last, right.split('/').last),
      );
    final entries = <Object>[...sortedFolders, ...directTracks];
    if (entries.isEmpty) return const Center(child: Text('No audio found'));

    if (settings.layout == 'grid') {
      return GridView.builder(
        padding: const EdgeInsets.all(8),
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 220,
          mainAxisExtent: 150,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
        ),
        itemCount: entries.length,
        itemBuilder: (context, index) {
          final entry = entries[index];
          final folderPath = entry is String ? entry : null;
          final track = entry is AudioTrack ? entry : null;
          final title = folderPath != null
              ? folderPath.split('/').last
              : _displayTitle(track!, settings);
          final key = folderPath != null
              ? _folderSelectionKey(folderPath)
              : _fileSelectionKey(track!.path);
          final selected = _selectedPaths.contains(key);
          final labelColor = folderPath != null
              ? _folderLabelColor(folderPath, Theme.of(context))
              : _labelColor(track!.path, Theme.of(context));
          final folderStatisticsForEntry = folderPath == null
              ? null
              : folderStatistics[folderPath];
          return Card(
            color: selected
                ? Theme.of(context).colorScheme.secondaryContainer
                : null,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _selectionMode
                  ? () => _toggleSelection(key)
                  : folderPath != null
                  ? () => unawaited(_openFolder(folderPath))
                  : () => unawaited(_openTrack(track!, queue: directTracks)),
              onLongPress: () => _beginSelection(key),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_selectionMode)
                      Align(
                        alignment: Alignment.topRight,
                        child: Icon(
                          selected
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          size: 20,
                          color: selected
                              ? Theme.of(context).colorScheme.primary
                              : Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    SizedBox(
                      height: 52,
                      child: Center(
                        child: _AudioArtworkThumbnail(
                          path: track?.path,
                          size: 52,
                          icon: folderPath != null
                              ? Icons.folder
                              : Icons.music_note,
                          iconSize: 34,
                          iconColor: folderPath != null
                              ? labelColor
                              : fileTypeColor(context, FileTypeColor.audio),
                        ),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      key: ValueKey<Color>(labelColor),
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style:
                          (track == null
                                  ? _audioNameStyle(Theme.of(context))
                                  : _audioItemNameStyle(Theme.of(context)))
                              ?.copyWith(color: labelColor),
                    ),
                    if (track != null)
                      Wrap(
                        spacing: 8,
                        runSpacing: 2,
                        children: [
                          if (settings.showLength)
                            _AudioTrackDuration(path: track.path),
                          if (settings.showSize)
                            Text(
                              formatBytes(track.size),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          if (settings.showDate &&
                              track.modifiedMilliseconds > 0)
                            Text(
                              DateTime.fromMillisecondsSinceEpoch(
                                track.modifiedMilliseconds,
                              ).toLocal().toString().substring(0, 16),
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    if (track == null && folderStatisticsForEntry != null)
                      Text(
                        '${folderStatisticsForEntry.audioFiles} audio files'
                        '${settings.showSize ? ' · ${formatBytes(folderStatisticsForEntry.totalBytes)}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _folderDetailsStyle(Theme.of(context)),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }
    return ListView(
      children: [
        for (final folder in sortedFolders)
          _folderTile(
            folder,
            settings: settings,
            statistics: folderStatistics[folder],
          ),
        ...directTracks.map(
          (track) => _trackTile(
            track,
            settings,
            queue: directTracks,
            showFolder: false,
            allowSelection: true,
          ),
        ),
      ],
    );
  }

  Widget _folderTile(
    String relativePath, {
    required AudioPageSettings settings,
    required ({int audioFiles, int totalBytes})? statistics,
    bool showPath = false,
  }) {
    final key = _folderSelectionKey(relativePath);
    final selected = _selectedPaths.contains(key);
    final labelColor = _folderLabelColor(relativePath, Theme.of(context));
    return ListTile(
      selected: selected,
      selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
      leading: _selectionMode
          ? Checkbox(value: selected, onChanged: (_) => _toggleSelection(key))
          : Icon(Icons.folder, color: labelColor),
      title: Text(
        relativePath.split('/').last,
        style: TextStyle(color: labelColor),
      ),
      subtitle: statistics == null
          ? (showPath ? Text(relativePath) : null)
          : Text.rich(
              TextSpan(
                children: [
                  if (showPath) TextSpan(text: '$relativePath · '),
                  TextSpan(
                    text: [
                      '${statistics.audioFiles} audio files',
                      if (settings.showSize) formatBytes(statistics.totalBytes),
                    ].join(' · '),
                    style: _folderDetailsStyle(Theme.of(context)),
                  ),
                ],
              ),
            ),
      trailing: _selectionMode ? null : const Icon(Icons.chevron_right),
      onTap: _selectionMode
          ? () => _toggleSelection(key)
          : () => unawaited(_openFolder(relativePath)),
      onLongPress: () => _beginSelection(key),
    );
  }

  Widget _buildTrackList(
    List<AudioTrack> tracks,
    List<AudioTrack> queue,
    AudioPageSettings settings, {
    required bool showFolder,
    bool forceQueue = false,
    bool allowSelection = false,
    Widget Function(AudioTrack)? trailingBuilder,
  }) {
    if (tracks.isEmpty) return const Center(child: Text('No audio found'));
    if (settings.layout == 'grid') {
      return GridView.builder(
        padding: const EdgeInsets.all(8),
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 220,
          mainAxisExtent: trailingBuilder == null ? 150 : 190,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
        ),
        itemCount: tracks.length,
        itemBuilder: (context, index) {
          final track = tracks[index];
          final selected = _selectedPaths.contains(
            _fileSelectionKey(track.path),
          );
          return Card(
            color: selected
                ? Theme.of(context).colorScheme.secondaryContainer
                : null,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: allowSelection && _selectionMode
                  ? () => _toggleSelection(_fileSelectionKey(track.path))
                  : () => unawaited(
                      _openTrack(track, queue: queue, forceQueue: forceQueue),
                    ),
              onLongPress: allowSelection
                  ? () => _beginSelection(_fileSelectionKey(track.path))
                  : null,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if ((_selectionMode && allowSelection) ||
                        trailingBuilder != null)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          if (_selectionMode && allowSelection)
                            Icon(
                              selected
                                  ? Icons.check_circle
                                  : Icons.radio_button_unchecked,
                              size: 20,
                              color: selected
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(
                                      context,
                                    ).colorScheme.onSurfaceVariant,
                            )
                          else
                            const SizedBox(width: 24, height: 24),
                          if (!_selectionMode && trailingBuilder != null)
                            trailingBuilder(track)
                          else
                            const SizedBox(width: 24, height: 24),
                        ],
                      ),
                    SizedBox(
                      height: 52,
                      child: Center(
                        child: _AudioArtworkThumbnail(
                          path: track.path,
                          size: 52,
                          icon: Icons.music_note,
                          iconSize: 34,
                          iconColor: fileTypeColor(
                            context,
                            FileTypeColor.audio,
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      key: ValueKey<Color>(
                        _labelColor(track.path, Theme.of(context)),
                      ),
                      _displayTitle(track, settings),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: _audioItemNameStyle(Theme.of(context))?.copyWith(
                        color: _labelColor(track.path, Theme.of(context)),
                      ),
                    ),
                    if (settings.showLength)
                      _AudioTrackDuration(path: track.path),
                    if (showFolder)
                      Text(
                        track.folder,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }
    return ListView.builder(
      itemCount: tracks.length,
      itemBuilder: (context, index) => _trackTile(
        tracks[index],
        settings,
        queue: queue,
        showFolder: showFolder,
        forceQueue: forceQueue,
        allowSelection: allowSelection,
        trailingBuilder: trailingBuilder,
      ),
    );
  }

  Widget _trackTile(
    AudioTrack track,
    AudioPageSettings settings, {
    required List<AudioTrack> queue,
    required bool showFolder,
    bool forceQueue = false,
    bool allowSelection = false,
    Widget Function(AudioTrack)? trailingBuilder,
  }) {
    final locationDetails = <String>[
      if (showFolder) track.folder,
      if (settings.showPath) track.path,
    ].where((part) => part.isNotEmpty).toList();
    final title = _displayTitle(track, settings);
    final key = _fileSelectionKey(track.path);
    final selected = _selectedPaths.contains(key);
    final labelColor = _labelColor(track.path, Theme.of(context));
    return ListTile(
      selected: selected,
      selectedTileColor: Theme.of(context).colorScheme.secondaryContainer,
      leading: _selectionMode && allowSelection
          ? Checkbox(value: selected, onChanged: (_) => _toggleSelection(key))
          : _AudioArtworkThumbnail(
              path: track.path,
              size: 40,
              icon: Icons.music_note,
              iconSize: 24,
              iconColor: fileTypeColor(context, FileTypeColor.audio),
            ),
      title: _AudioNameText(name: title, settings: settings, color: labelColor),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 2,
            children: [
              if (settings.showLength) _AudioTrackDuration(path: track.path),
              if (settings.showSize)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    formatBytes(track.size),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              if (settings.showDate && track.modifiedMilliseconds > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Text(
                    DateTime.fromMillisecondsSinceEpoch(
                      track.modifiedMilliseconds,
                    ).toLocal().toString().substring(0, 16),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
          if (locationDetails.isNotEmpty)
            Text(
              locationDetails.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
      trailing: _selectionMode && allowSelection
          ? null
          : trailingBuilder?.call(track) ?? const Icon(Icons.play_arrow),
      onTap: allowSelection && _selectionMode
          ? () => _toggleSelection(key)
          : () => unawaited(
              _openTrack(track, queue: queue, forceQueue: forceQueue),
            ),
      onLongPress: allowSelection ? () => _beginSelection(key) : null,
    );
  }

  Widget _buildLastPlayed(
    List<AudioTrack> visibleTracks,
    AudioPageSettings settings,
  ) {
    final byPath = {for (final track in visibleTracks) track.path: track};
    final tracks = _recentPaths
        .map((path) => byPath[path])
        .whereType<AudioTrack>()
        .toList();
    if (tracks.isEmpty) {
      return const Center(child: Text('No recently played audio'));
    }
    return Column(
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _clearRecentPaths,
            icon: const Icon(Icons.delete_outline),
            label: const Text('Clear history'),
          ),
        ),
        Expanded(
          child: _buildTrackList(
            tracks,
            tracks,
            settings,
            showFolder: true,
            forceQueue: true,
            allowSelection: true,
          ),
        ),
      ],
    );
  }

  Widget _buildPlaylists(List<AudioTrack> visibleTracks) {
    return ListView(
      children: [
        ListTile(
          leading: const Icon(Icons.add),
          title: const Text('Create playlist from this view/folder'),
          subtitle: Text(
            '${_tracksForPlaylist(visibleTracks).length} available tracks',
          ),
          onTap: () =>
              unawaited(_createPlaylist(_tracksForPlaylist(visibleTracks))),
        ),
        if (_playlists.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('No saved playlists')),
          ),
        for (final playlist in _playlists)
          ListTile(
            leading: const Icon(Icons.queue_music),
            title: Text(playlist.name),
            subtitle: Text('${playlist.trackPaths.length} tracks'),
            trailing: PopupMenuButton<String>(
              onSelected: (action) async {
                if (action == 'rename') {
                  await _renamePlaylist(playlist);
                } else if (action == 'delete') {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (dialogContext) => AlertDialog(
                      title: const Text('Delete playlist?'),
                      content: Text('Delete "${playlist.name}"?'),
                      actions: [
                        TextButton(
                          onPressed: () =>
                              Navigator.of(dialogContext).pop(false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () =>
                              Navigator.of(dialogContext).pop(true),
                          child: const Text('Delete'),
                        ),
                      ],
                    ),
                  );
                  if (confirmed == true) {
                    await _deletePlaylist(playlist);
                  }
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'rename', child: Text('Rename playlist')),
                PopupMenuItem(value: 'delete', child: Text('Delete playlist')),
              ],
            ),
            onTap: () => setState(() => _openedPlaylist = playlist),
          ),
      ],
    );
  }

  List<AudioTrack> _tracksForPlaylist(List<AudioTrack> visibleTracks) {
    final settings = ref.read(audioPageSettingsProvider);
    return settings.viewMode == 'folders'
        ? _tracksForCurrentFolder(visibleTracks)
        : visibleTracks;
  }

  Widget _buildPlaylistTracks(
    AudioPlaylist playlist,
    List<AudioTrack> visibleTracks,
    AudioPageSettings settings,
  ) {
    final byPath = {for (final track in visibleTracks) track.path: track};
    final tracks = playlist.trackPaths
        .map((path) => byPath[path])
        .whereType<AudioTrack>()
        .toList();
    return Column(
      children: [
        Material(
          color: Theme.of(context).colorScheme.surfaceContainerLow,
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.play_arrow),
                title: const Text('Play playlist'),
                subtitle: Text(
                  '${tracks.length} available of ${playlist.trackPaths.length} tracks',
                ),
                onTap: tracks.isEmpty
                    ? null
                    : () => unawaited(
                        _openTrack(
                          tracks.first,
                          queue: tracks,
                          forceQueue: true,
                        ),
                      ),
              ),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () => unawaited(_renamePlaylist(playlist)),
                    icon: const Icon(Icons.edit),
                    label: const Text('Rename'),
                  ),
                  TextButton.icon(
                    onPressed: () => unawaited(_addTracksToPlaylist(playlist)),
                    icon: const Icon(Icons.playlist_add),
                    label: const Text('Add audios'),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: _buildTrackList(
            tracks,
            tracks,
            settings,
            showFolder: true,
            forceQueue: true,
            allowSelection: true,
            trailingBuilder: (track) {
              final index = playlist.trackPaths.indexOf(track.path);
              return PopupMenuButton<String>(
                tooltip: 'Edit playlist track',
                onSelected: (action) {
                  if (action == 'up') {
                    unawaited(_movePlaylistTrack(playlist, track.path, -1));
                  } else if (action == 'down') {
                    unawaited(_movePlaylistTrack(playlist, track.path, 1));
                  } else if (action == 'remove') {
                    unawaited(_removePlaylistTrack(playlist, track.path));
                  }
                },
                itemBuilder: (context) => [
                  if (index > 0)
                    const PopupMenuItem(
                      value: 'up',
                      child: Text('Move earlier'),
                    ),
                  if (index >= 0 && index < playlist.trackPaths.length - 1)
                    const PopupMenuItem(
                      value: 'down',
                      child: Text('Move later'),
                    ),
                  const PopupMenuItem(
                    value: 'remove',
                    child: Text('Remove from playlist'),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _AudioSelectionTarget {
  const _AudioSelectionTarget({required this.path, required this.isDirectory});

  final String path;
  final bool isDirectory;
}

class _AudioTrackPicker extends StatefulWidget {
  const _AudioTrackPicker({
    required this.tracks,
    required this.drivePath,
    required this.driveName,
    required this.existingPaths,
  });

  final List<AudioTrack> tracks;
  final String drivePath;
  final String driveName;
  final Set<String> existingPaths;

  @override
  State<_AudioTrackPicker> createState() => _AudioTrackPickerState();
}

class _AudioTrackPickerState extends State<_AudioTrackPicker> {
  final List<String> _selectedPaths = [];
  String _currentFolder = '';
  String _query = '';

  String _relativePath(String path) {
    final normalizedPath = path.replaceAll('\\', '/');
    final normalizedRoot = widget.drivePath.replaceAll('\\', '/');
    if (normalizedPath == normalizedRoot) return '';
    final prefix = normalizedRoot.endsWith('/')
        ? normalizedRoot
        : '$normalizedRoot/';
    return normalizedPath.startsWith(prefix)
        ? normalizedPath.substring(prefix.length)
        : normalizedPath;
  }

  String _parentPath(String relativePath) {
    final slash = relativePath.lastIndexOf('/');
    return slash < 0 ? '' : relativePath.substring(0, slash);
  }

  List<String> _childFolders() {
    final children = <String>{};
    final prefix = _currentFolder.isEmpty ? '' : '$_currentFolder/';
    for (final track in widget.tracks) {
      final parent = _parentPath(_relativePath(track.path));
      if (parent == _currentFolder) continue;
      if (prefix.isNotEmpty && !parent.startsWith(prefix)) continue;
      final remaining = prefix.isEmpty
          ? parent
          : parent.substring(prefix.length);
      if (remaining.isEmpty) continue;
      children.add(remaining.split('/').first);
    }
    return children.toList()..sort(compareStorageNames);
  }

  List<AudioTrack> _currentTracks() {
    final query = _query.trim().toLowerCase();
    if (query.isNotEmpty) {
      return widget.tracks.where((track) {
        return track.title.toLowerCase().contains(query) ||
            track.folder.toLowerCase().contains(query) ||
            _relativePath(track.path).toLowerCase().contains(query);
      }).toList();
    }
    return widget.tracks
        .where(
          (track) => _parentPath(_relativePath(track.path)) == _currentFolder,
        )
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final searching = _query.trim().isNotEmpty;
    final folders = searching ? const <String>[] : _childFolders();
    final tracks = _currentTracks();
    final folderTitle = searching
        ? 'Search results across storage'
        : _currentFolder.isEmpty
        ? widget.driveName
        : _currentFolder;
    return AlertDialog(
      title: const Text('Add audio files'),
      content: SizedBox(
        width: 520,
        height: MediaQuery.sizeOf(context).height * 0.58,
        child: Column(
          children: [
            TextField(
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Search all audio files',
                isDense: true,
              ),
              onChanged: (value) => setState(() => _query = value),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                IconButton(
                  tooltip: 'Go to parent folder',
                  onPressed: _currentFolder.isEmpty || searching
                      ? null
                      : () => setState(
                          () => _currentFolder = _parentPath(_currentFolder),
                        ),
                  icon: const Icon(Icons.arrow_back),
                ),
                Expanded(
                  child: Text(
                    folderTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final folder in folders)
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(folder),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => setState(() {
                        _currentFolder = _currentFolder.isEmpty
                            ? folder
                            : '$_currentFolder/$folder';
                      }),
                    ),
                  for (final track in tracks)
                    CheckboxListTile(
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      value:
                          widget.existingPaths.contains(track.path) ||
                          _selectedPaths.contains(track.path),
                      onChanged: widget.existingPaths.contains(track.path)
                          ? null
                          : (selected) => setState(() {
                              if (selected == true) {
                                _selectedPaths.add(track.path);
                              } else {
                                _selectedPaths.remove(track.path);
                              }
                            }),
                      title: Text(track.title, maxLines: 1),
                      subtitle: Text(
                        _parentPath(_relativePath(track.path)),
                        maxLines: 1,
                      ),
                    ),
                  if (folders.isEmpty && tracks.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(20),
                      child: Center(child: Text('No matching audio files')),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          onPressed: _selectedPaths.isEmpty
              ? null
              : () => Navigator.pop(context, [
                  for (final path in _selectedPaths)
                    widget.tracks.firstWhere((track) => track.path == path),
                ]),
          icon: const Icon(Icons.playlist_add),
          label: Text('Add ${_selectedPaths.length}'),
        ),
      ],
    );
  }
}

TextStyle? _audioNameStyle(ThemeData theme) => theme.textTheme.titleMedium
    ?.copyWith(fontSize: (theme.textTheme.titleMedium?.fontSize ?? 16) + 1);

TextStyle? _audioItemNameStyle(ThemeData theme) {
  final style = _audioNameStyle(theme);
  return style?.copyWith(fontSize: (style.fontSize ?? 17) - 1);
}

TextStyle? _folderDetailsStyle(ThemeData theme) => theme.textTheme.bodySmall
    ?.copyWith(fontSize: (theme.textTheme.bodySmall?.fontSize ?? 12) - 1);

class _AudioNameText extends StatelessWidget {
  const _AudioNameText({
    required this.name,
    required this.settings,
    required this.color,
  });

  final String name;
  final AudioPageSettings settings;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = _audioItemNameStyle(theme)?.copyWith(color: color);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: settings.scrollLongNames
          ? MarqueeText(
              key: ValueKey<Color>(color),
              name,
              style: style,
              styleMode: MarqueeStyle.pauseAndLoop,
              gapSizeFactor: 2.5,
            )
          : Text(
              key: ValueKey<Color>(color),
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
    );
  }
}

class _AudioArtworkThumbnail extends ConsumerStatefulWidget {
  const _AudioArtworkThumbnail({
    required this.path,
    required this.size,
    required this.icon,
    required this.iconSize,
    required this.iconColor,
  });

  final String? path;
  final double size;
  final IconData icon;
  final double iconSize;
  final Color iconColor;

  @override
  ConsumerState<_AudioArtworkThumbnail> createState() =>
      _AudioArtworkThumbnailState();
}

class _AudioArtworkThumbnailState
    extends ConsumerState<_AudioArtworkThumbnail> {
  late Future<Uint8List?> _artwork;
  bool _reportedError = false;

  @override
  void initState() {
    super.initState();
    _loadArtwork();
  }

  @override
  void didUpdateWidget(covariant _AudioArtworkThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _loadArtwork();
  }

  void _loadArtwork() {
    _reportedError = false;
    final path = widget.path;
    _artwork = path == null
        ? Future.value(null)
        : ref.read(audioPlayerRepositoryProvider).getArtwork(path);
  }

  Widget _placeholder() => Center(
    child: Icon(widget.icon, size: widget.iconSize, color: widget.iconColor),
  );

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: widget.size,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: FutureBuilder<Uint8List?>(
        key: ValueKey(widget.path),
        future: _artwork,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            if (!_reportedError) {
              _reportedError = true;
              debugPrint(
                'Could not load audio artwork for ${widget.path}: '
                '${snapshot.error}',
              );
            }
            return _placeholder();
          }
          final bytes = snapshot.data;
          if (bytes == null || bytes.isEmpty) return _placeholder();
          return Image.memory(
            bytes,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (context, error, stackTrace) {
              debugPrint(
                'Could not display audio artwork for ${widget.path}: $error',
              );
              return _placeholder();
            },
          );
        },
      ),
    ),
  );
}

class _AudioTrackDuration extends ConsumerStatefulWidget {
  const _AudioTrackDuration({required this.path});

  final String path;

  @override
  ConsumerState<_AudioTrackDuration> createState() =>
      _AudioTrackDurationState();
}

class _AudioTrackDurationState extends ConsumerState<_AudioTrackDuration> {
  late Future<int?> _duration;
  bool _reportedError = false;

  @override
  void initState() {
    super.initState();
    _loadDuration();
  }

  @override
  void didUpdateWidget(covariant _AudioTrackDuration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _loadDuration();
  }

  void _loadDuration() {
    _reportedError = false;
    _duration = ref
        .read(audioPlayerRepositoryProvider)
        .getTrackDuration(widget.path);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int?>(
    future: _duration,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        if (!_reportedError) {
          _reportedError = true;
          debugPrint(
            'Could not load audio duration for ${widget.path}: ${snapshot.error}',
          );
        }
        return const SizedBox.shrink();
      }
      final duration = snapshot.data;
      if (duration == null || duration <= 0) return const SizedBox.shrink();
      final label = _formatAudioDuration(duration);
      return Text(label, style: Theme.of(context).textTheme.bodySmall);
    },
  );
}

String _formatAudioDuration(int durationMilliseconds) {
  final totalSeconds = durationMilliseconds ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final secondsText = seconds.toString().padLeft(2, '0');
  return hours > 0
      ? '$hours:${minutes.toString().padLeft(2, '0')}:$secondsText'
      : '$minutes:$secondsText';
}
