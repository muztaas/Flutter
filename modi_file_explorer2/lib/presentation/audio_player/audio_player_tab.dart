import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/filesystem/file_change_notifier.dart';
import '../../core/providers/audio_page_settings_provider.dart';
import '../../core/providers/audio_player_provider.dart';
import '../../core/providers/sort_rules_provider.dart';
import '../../core/providers/storage_providers.dart';
import '../../core/tabs/tabs_manager.dart';
import '../../core/utils/file_type_colors.dart';
import '../../domain/entities/audio_play_mode.dart';
import '../../domain/entities/audio_playback_state.dart';
import '../../domain/entities/audio_playlist.dart';
import '../../domain/entities/audio_repeat_mode.dart';
import '../../domain/entities/audio_track.dart';
import '../common/detected_content_recovery.dart';
import '../../domain/entities/sort_rule.dart';
import '../../domain/entities/storage_device.dart';
import '../../domain/repositories/audio_player_repository.dart';
import '../../domain/usecases/resolve_effective_sort_rule.dart';
import '../common/animated_bar_visibility.dart';
import 'audio_playback_selection.dart';

class AudioPlayerTab extends ConsumerStatefulWidget {
  const AudioPlayerTab({
    super.key,
    required this.path,
    required this.extensions,
    required this.onTitleChanged,
    required this.onBack,
    this.queuePaths,
    this.initialMode,
  });

  final String path;
  final Set<String> extensions;
  final List<String>? queuePaths;
  final AudioPlayMode? initialMode;
  final ValueChanged<String> onTitleChanged;
  final VoidCallback onBack;

  @override
  ConsumerState<AudioPlayerTab> createState() => _AudioPlayerTabState();
}

class _AudioPlayerTabState extends ConsumerState<AudioPlayerTab>
    with WidgetsBindingObserver {
  StreamSubscription<AudioPlaybackState>? _subscription;
  StreamSubscription<FileChangeEvent>? _fileChangeSubscription;
  AudioPlaybackState _state = const AudioPlaybackState();
  List<AudioTrack> _folderTracks = const [];
  List<AudioTrack> _playlistTracks = const [];
  AudioPlayMode? _mode;
  String? _currentPlaylistName;
  String? _currentPath;
  String? _folderTracksFolderPath;
  String? _folderTracksLoadingPath;
  String? _loadError;
  double? _seekPreviewMilliseconds;
  Uint8List? _artworkBytes;
  String? _artworkPath;
  int _artworkRequestId = 0;
  bool _nameLayerVisible = true;
  bool _isClosing = false;
  bool _autoExitTriggered = false;
  String? _playlistQueueBeingRestored;
  int _loadRequestId = 0;
  int _playbackEventRevision = 0;
  Future<void> _playbackStatusUpdates = Future<void>.value();
  String? _lastRecordedPath;
  String? _lastCompletedPath;
  String? _pendingOpenPath;
  bool _appPaused = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appPaused = state == AppLifecycleState.paused;
    if (state == AppLifecycleState.paused) {
      unawaited(_pauseIfBackgroundAudioDisabled());
    }
  }

  Future<void> _pauseIfBackgroundAudioDisabled() async {
    await ref.read(audioPageSettingsProvider.notifier).ready;
    if (!mounted || !_appPaused || !_state.isPlaying) return;
    if (!ref.read(audioPageSettingsProvider).allowBackgroundPlayback) {
      await _togglePlayback();
    }
  }

  List<AudioTrack> get _activeQueue => switch (_mode) {
    AudioPlayMode.singleTrack =>
      _folderTracks.where((track) => track.path == _currentPath).toList(),
    AudioPlayMode.playlist => _playlistTracks,
    _ => _folderTracks,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subscription = ref
        .read(audioPlayerRepositoryProvider)
        .states
        .listen(_onPlaybackState);
    _fileChangeSubscription = FileChangeNotifier.instance.changes.listen(
      _onFileChanges,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_restorePlaybackOrOpenInitialTrack());
    });
  }

  @override
  void didUpdateWidget(covariant AudioPlayerTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.initialMode != widget.initialMode ||
        !_sameQueuePaths(oldWidget.queuePaths, widget.queuePaths)) {
      unawaited(_openTrack(widget.path, playImmediately: true));
    }
  }

  bool _sameQueuePaths(List<String>? left, List<String>? right) {
    if (identical(left, right)) return true;
    if (left == null || right == null || left.length != right.length) {
      return false;
    }
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription?.cancel());
    unawaited(_fileChangeSubscription?.cancel());
    super.dispose();
  }

  Future<void> _restorePlaybackOrOpenInitialTrack() async {
    final repository = ref.read(audioPlayerRepositoryProvider);
    try {
      final revision = _playbackEventRevision;
      final fetchedPlayback = await repository.getPlaybackState();
      final playback = revision == _playbackEventRevision
          ? fetchedPlayback
          : _state;
      final activePlayback = playback;
      if (!mounted || _isClosing) return;
      if (!shouldRestoreAudioPlayback(
        playback: activePlayback,
        requestedPath: widget.path,
      )) {
        await _openTrack(
          widget.path,
          playImmediately: (activePlayback?.queueLength ?? 0) > 0,
        );
        return;
      }

      if (activePlayback == null) return;
      final activePath = activePlayback.path!;
      _currentPath = activePath;
      _mode = _modeFromName(activePlayback.mode);
      setState(() {
        _state = activePlayback;
        _loadError = null;
      });
      widget.onTitleChanged(activePlayback.title ?? _fileName(activePath));
      unawaited(_loadArtwork(activePath));
      _folderTracksFolderPath = File(activePath).parent.path;
      _folderTracks = await _createFolderSnapshot(
        activePath,
        repository,
        useInitialQueuePaths: _mode != AudioPlayMode.playlist,
      );
      if (_mode == AudioPlayMode.playlist &&
          activePlayback.queuePaths.isNotEmpty) {
        _playlistTracks = await repository.tracksForPaths(
          activePlayback.queuePaths,
        );
        _currentPlaylistName = 'Playlist';
      }
    } catch (error) {
      if (!mounted || _isClosing) return;
      debugPrint('Could not restore active audio playback state: $error');
      setState(() {
        _loadError = 'Could not reconnect to audio playback: $error';
      });
    }
  }

  Future<void> _openTrack(String path, {bool playImmediately = false}) async {
    final requestId = ++_loadRequestId;
    _pendingOpenPath = path;
    _currentPath = path;
    _folderTracks = const [];
    _folderTracksFolderPath = File(path).parent.path;
    _playlistTracks = const [];
    _currentPlaylistName = null;
    if (mounted) {
      setState(() {
        _loadError = null;
        _state = const AudioPlaybackState(isLoading: true);
      });
    }
    try {
      await _requestNotificationPermissionIfNeeded();
      if (!mounted || _isClosing || requestId != _loadRequestId) return;
      final repository = ref.read(audioPlayerRepositoryProvider);
      final mode = widget.initialMode ?? await _loadPlayMode();
      if (!mounted || _isClosing || requestId != _loadRequestId) return;
      final queue = initialAudioQueueForSelection(
        path: path,
        mode: mode,
        queuePaths: widget.queuePaths,
      );
      await playAudioSelection(
        repository: repository,
        queue: queue,
        path: path,
        mode: mode,
        preservePlayback: !playImmediately,
      );
      if (!mounted || _isClosing || requestId != _loadRequestId) return;
      _mode = mode;
      _currentPath = path;
      final settingsController = ref.read(audioPageSettingsProvider.notifier);
      await settingsController.ready;
      if (!playImmediately &&
          !ref.read(audioPageSettingsProvider).autoPlayOnOpen) {
        await repository.togglePlayback();
      }
      if (!mounted || _isClosing || requestId != _loadRequestId) return;
      try {
        final folderTracks = await _createFolderSnapshot(path, repository);
        if (!mounted || _isClosing || requestId != _loadRequestId) return;
        setState(() {
          _folderTracks = folderTracks;
          _folderTracksFolderPath = File(path).parent.path;
        });
        if (mode == AudioPlayMode.folder &&
            _mode == mode &&
            _currentPath == path) {
          final index = folderTracks.indexWhere((track) => track.path == path);
          if (index >= 0) {
            await playAudioSelection(
              repository: repository,
              queue: folderTracks,
              path: path,
              mode: mode,
              preservePlayback: true,
            );
          }
        }
      } catch (error) {
        if (mounted && requestId == _loadRequestId) {
          _showPlaybackError('Could not load tracks in this folder: $error');
        }
      }
    } catch (error) {
      if (!mounted || requestId != _loadRequestId) return;
      if (_pendingOpenPath == path) _pendingOpenPath = null;
      setState(() {
        _loadError = 'Could not play ${_fileName(path)}: $error';
        _state = AudioPlaybackState(
          title: _fileName(path),
          folder: _folderName(path),
          path: path,
          error: _loadError,
        );
      });
    }
  }

  Future<List<AudioTrack>> _createFolderSnapshot(
    String path,
    AudioPlayerRepository repository, {
    bool useInitialQueuePaths = true,
  }) async {
    await ref.read(sortRulesProvider.notifier).ready;
    final devices =
        ref.read(availableStorageDevicesProvider).asData?.value ??
        const <StorageDevice>[];
    final folderPath = File(path).parent.path;
    final normalizedFolder = normalizeSortPath(folderPath);
    final roots =
        devices.map((device) => device).where((device) {
          final root = normalizeSortPath(device.path);
          return normalizedFolder == root ||
              normalizedFolder.startsWith('$root/');
        }).toList()..sort(
          (left, right) => normalizeSortPath(
            right.path,
          ).length.compareTo(normalizeSortPath(left.path).length),
        );
    final drivePath = roots.isEmpty ? folderPath : roots.first.path;
    final driveId = roots.isEmpty ? null : roots.first.id;
    final rules =
        ref.read(sortRulesProvider).asData?.value ?? const <SortRule>[];
    final rule = resolveEffectiveSortRule(
      rules: rules,
      drivePath: drivePath,
      driveId: driveId,
      folderPath: folderPath,
    );
    return repository.tracksInFolder(
      path,
      extensions: widget.extensions,
      orderedPaths: useInitialQueuePaths ? widget.queuePaths : null,
      sortField: rule?.field ?? SortField.name,
      sortOrder: rule?.order ?? SortOrder.ascending,
    );
  }

  Future<AudioPlayMode> _loadPlayMode() async {
    final initialMode = widget.initialMode;
    if (initialMode != null) return initialMode;
    final preferences = await SharedPreferences.getInstance();
    return AudioPlayMode.values
            .where(
              (mode) =>
                  mode != AudioPlayMode.playlist &&
                  mode.name == preferences.getString('audio.playMode'),
            )
            .firstOrNull ??
        AudioPlayMode.folder;
  }

  Future<void> _requestNotificationPermissionIfNeeded() async {
    if (!Platform.isAndroid) return;
    final permissionStatus = await Permission.notification.status;
    if (permissionStatus.isGranted) return;
    final preferences = await SharedPreferences.getInstance();
    if (preferences.getBool('audio.notificationPermissionAsked') ?? false) {
      return;
    }
    await preferences.setBool('audio.notificationPermissionAsked', true);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Allow audio notifications?'),
        content: const Text(
          'Notifications show the current track and let you control audio '
          'while the app is in the background.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    await Permission.notification.request();
  }

  void _onPlaybackState(AudioPlaybackState state) {
    if (!mounted || _isClosing) return;
    _playbackEventRevision++;
    final statusTransition = resolveAudioPlaybackStatusTransition(
      state: state,
      lastRecordedPath: _lastRecordedPath,
      lastCompletedPath: _lastCompletedPath,
    );
    if (statusTransition.shouldMarkCompleted) {
      _lastCompletedPath = statusTransition.completedPath;
      _queuePlaybackStatusUpdate(
        () => _markPlaybackCompleted(statusTransition.completedPath!),
      );
    }
    if (_pendingOpenPath != null && state.path != _pendingOpenPath) return;
    if (_pendingOpenPath == state.path) _pendingOpenPath = null;
    setState(() => _state = state);
    _mode = _modeFromName(state.mode);
    if (state.path != null) {
      _currentPath = state.path;
      if (_mode == AudioPlayMode.playlist) {
        unawaited(_ensurePlaylistFolderTracks(state.path!));
      }
      if (statusTransition.shouldRecordCurrentPath) {
        _lastRecordedPath = state.path;
        if (!state.isPlaybackCompleted) {
          _queuePlaybackStatusUpdate(
            () => _recordRecentlyPlayed(
              state.path!,
              previousPath: statusTransition.previousPath,
              previousCompleted: statusTransition.previousCompleted,
            ),
          );
        }
        if (_lastCompletedPath != state.path) _lastCompletedPath = null;
      } else if (!state.isPlaybackCompleted &&
          _lastCompletedPath == state.path) {
        _lastCompletedPath = null;
      }
      if (_artworkPath != state.path) {
        unawaited(_loadArtwork(state.path!));
      }
    }
    if (_mode == AudioPlayMode.playlist &&
        state.queuePaths.isNotEmpty &&
        !_sameQueuePaths(
          _playlistTracks.map((track) => track.path).toList(),
          state.queuePaths,
        )) {
      unawaited(_restorePlaylistQueue(state.queuePaths));
    }
    unawaited(_maybeExitAfterPlayback(state));
    if (state.notificationTapped) {
      final tab = TabsManager.instance.audioPlayerTab;
      if (tab != null) TabsManager.instance.focusTabById(tab.id);
    }

    final title = state.title;
    if (title != null && title.isNotEmpty) {
      widget.onTitleChanged(title);
    }
    if (state.error != null && state.error!.isNotEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(state.error!)));
    }
    if (state.isStopped) {
      _isClosing = true;
      final tab = TabsManager.instance.audioPlayerTab;
      if (tab != null) TabsManager.instance.closeTab(tab);
    }
  }

  Future<void> _ensurePlaylistFolderTracks(String path) async {
    final folderPath = File(path).parent.path;
    if (_folderTracksFolderPath == folderPath ||
        _folderTracksLoadingPath == folderPath) {
      return;
    }
    _folderTracksLoadingPath = folderPath;
    try {
      final tracks = await _createFolderSnapshot(
        path,
        ref.read(audioPlayerRepositoryProvider),
        useInitialQueuePaths: false,
      );
      if (!mounted ||
          _mode != AudioPlayMode.playlist ||
          File(_currentPath ?? path).parent.path != folderPath) {
        return;
      }
      _folderTracks = tracks;
      _folderTracksFolderPath = folderPath;
      setState(() {});
    } catch (error) {
      if (mounted) {
        _showPlaybackError('Could not load tracks in this folder: $error');
      }
    } finally {
      if (_folderTracksLoadingPath == folderPath) {
        _folderTracksLoadingPath = null;
      }
    }
  }

  void _queuePlaybackStatusUpdate(Future<void> Function() update) {
    _playbackStatusUpdates = _playbackStatusUpdates.then((_) => update());
  }

  Future<void> _recordRecentlyPlayed(
    String path, {
    String? previousPath,
    required bool previousCompleted,
  }) async {
    try {
      await ref
          .read(audioPlayerRepositoryProvider)
          .recordRecentlyPlayed(
            path,
            previousPath: previousPath,
            previousCompleted: previousCompleted,
          );
    } catch (error) {
      debugPrint('Could not save recently played audio: $error');
    }
  }

  Future<void> _markPlaybackCompleted(String path) async {
    try {
      await ref
          .read(audioPlayerRepositoryProvider)
          .markAudioPlaybackCompleted(path);
    } catch (error) {
      debugPrint('Could not update completed audio status: $error');
    }
  }

  Future<void> _restorePlaylistQueue(List<String> paths) async {
    final signature = paths.join('\u0000');
    if (_playlistQueueBeingRestored == signature) return;
    _playlistQueueBeingRestored = signature;
    try {
      final tracks = await ref
          .read(audioPlayerRepositoryProvider)
          .tracksForPaths(paths);
      if (!mounted ||
          _mode != AudioPlayMode.playlist ||
          !_sameQueuePaths(_state.queuePaths, paths)) {
        return;
      }
      setState(() => _playlistTracks = tracks);
    } catch (error) {
      if (mounted) {
        _showPlaybackError('Could not restore the audio playlist: $error');
      }
    } finally {
      if (_playlistQueueBeingRestored == signature) {
        _playlistQueueBeingRestored = null;
      }
    }
  }

  Future<void> _maybeExitAfterPlayback(AudioPlaybackState state) async {
    if (_autoExitTriggered) return;
    await ref.read(audioPageSettingsProvider.notifier).ready;
    if (!mounted ||
        _isClosing ||
        _autoExitTriggered ||
        !shouldExitAudioPlayerAfterPlayback(
          state: state,
          exitAfterPlayback: ref
              .read(audioPageSettingsProvider)
              .exitPlayerAfterPlayback,
          repeatOverridesAutoExit: ref
              .read(audioPageSettingsProvider)
              .repeatOverridesAutoExit,
        )) {
      return;
    }
    _autoExitTriggered = true;
    _isClosing = true;
    widget.onBack();
  }

  Future<void> _loadArtwork(String path) async {
    final requestId = ++_artworkRequestId;
    _artworkPath = path;
    if (mounted) setState(() => _artworkBytes = null);
    try {
      final artwork = await ref
          .read(audioPlayerRepositoryProvider)
          .getArtwork(path);
      if (!mounted || requestId != _artworkRequestId || _artworkPath != path) {
        return;
      }
      setState(() => _artworkBytes = artwork);
    } catch (error) {
      if (!mounted || requestId != _artworkRequestId) return;
      debugPrint('Could not load audio artwork for $path: $error');
    }
  }

  Future<void> _changeMode(AudioPlayMode mode) async {
    if (_mode == mode || _folderTracks.isEmpty) return;
    final currentPath = _currentPath;
    if (currentPath == null) return;
    final previousMode = _mode;
    if (previousMode == null) return;
    try {
      final queue = switch (mode) {
        AudioPlayMode.singleTrack =>
          _folderTracks.where((track) => track.path == currentPath).toList(),
        AudioPlayMode.playlist => _playlistTracks,
        AudioPlayMode.folder => _folderTracks,
      };
      final index = queue.indexWhere((track) => track.path == currentPath);
      if (index < 0) {
        throw StateError('The current audio is no longer in the queue');
      }
      final preferences = await SharedPreferences.getInstance();
      if (mode != AudioPlayMode.playlist) {
        await preferences.setString('audio.playMode', mode.name);
      }
      try {
        if (mode == AudioPlayMode.singleTrack) {
          await ref
              .read(audioPlayerRepositoryProvider)
              .setRepeatMode(AudioRepeatMode.off);
        }
        await ref
            .read(audioPlayerRepositoryProvider)
            .play(queue, index, mode: mode.name, preservePlayback: true);
      } catch (_) {
        if (previousMode != AudioPlayMode.playlist) {
          await preferences.setString('audio.playMode', previousMode.name);
        }
        rethrow;
      }
      if (!mounted) return;
      setState(() {
        _mode = mode;
        if (mode != AudioPlayMode.playlist) _currentPlaylistName = null;
      });
    } catch (error) {
      if (!mounted) return;
      _showPlaybackError('Could not change the play mode: $error');
    }
  }

  void _onFileChanges(FileChangeEvent event) {
    if (_folderTracks.isEmpty || _isClosing) return;
    unawaited(_reconcileFileChanges(event));
  }

  Future<void> _reconcileFileChanges(FileChangeEvent event) async {
    final oldTracks = _folderTracks;
    final currentPath = _currentPath;
    if (currentPath == null) return;
    final oldIndex = oldTracks.indexWhere((track) => track.path == currentPath);
    final renames = <AudioTrack>[];
    final renamedTracksByOldPath = <String, AudioTrack>{};
    final removedPaths = <String>[];
    var changed = false;
    final updated = <AudioTrack>[];
    for (final track in oldTracks) {
      final rename = event.changes
          .where(
            (change) => change.oldPath == track.path && change.newPath != null,
          )
          .firstOrNull;
      if (rename != null) {
        final newPath = rename.newPath!;
        if (widget.extensions.contains(_extension(newPath))) {
          final renamedTrack = track.copyWith(
            path: newPath,
            title: _fileName(newPath),
            folder: _folderName(newPath),
          );
          updated.add(renamedTrack);
          renames.add(renamedTrack);
          renamedTracksByOldPath[track.path] = renamedTrack;
        } else {
          removedPaths.add(track.path);
        }
        changed = true;
        continue;
      }
      final isRelevantFolder = event.affectedFolders.contains(
        File(track.path).parent.path,
      );
      if (isRelevantFolder && !await File(track.path).exists()) {
        removedPaths.add(track.path);
        changed = true;
        continue;
      }
      updated.add(track);
    }
    if (!changed || !mounted || _isClosing) return;
    _folderTracks = updated;
    var nextCurrentPath =
        renamedTracksByOldPath[currentPath]?.path ?? currentPath;
    if (!updated.any((track) => track.path == nextCurrentPath)) {
      final currentWasRemoved = oldIndex >= 0;
      final nextTrack = oldTracks
          .skip(oldIndex + 1)
          .map((track) => renamedTracksByOldPath[track.path] ?? track)
          .firstWhere(
            (track) => updated.any((candidate) => candidate.path == track.path),
            orElse: () => const AudioTrack(path: '', title: '', folder: ''),
          );
      if (_mode != AudioPlayMode.folder ||
          !currentWasRemoved ||
          nextTrack.path.isEmpty) {
        _showPlaybackError('The current audio file was removed.');
        await ref.read(audioPlayerRepositoryProvider).stop();
        return;
      }
      nextCurrentPath = nextTrack.path;
    }
    _currentPath = nextCurrentPath;
    try {
      final repository = ref.read(audioPlayerRepositoryProvider);
      if (_mode == AudioPlayMode.folder) {
        for (final track in renames) {
          await repository.renameQueuedTrack(track);
        }
        for (final path in removedPaths) {
          await repository.removeQueuedTrack(path);
        }
      } else if (currentPath != nextCurrentPath) {
        final renamedCurrent = renames
            .where((track) => track.path == nextCurrentPath)
            .firstOrNull;
        if (renamedCurrent != null) {
          await repository.renameQueuedTrack(renamedCurrent);
        } else {
          await repository.removeQueuedTrack(currentPath);
        }
      }
    } catch (error) {
      if (mounted) {
        _showPlaybackError('Could not update the audio queue: $error');
      }
    }
  }

  Future<void> _togglePlayback() => _runPlayerAction(
    () => ref.read(audioPlayerRepositoryProvider).togglePlayback(),
    'Could not control audio playback',
  );

  Future<void> _skipPrevious() async {
    if (_mode == AudioPlayMode.singleTrack) {
      await _playAdjacentFolderTrack(-1);
      return;
    }
    await _runPlayerAction(
      () => ref.read(audioPlayerRepositoryProvider).skipPrevious(),
      'Could not go to the previous track',
    );
  }

  Future<void> _skipNext() async {
    if (_mode == AudioPlayMode.singleTrack) {
      await _playAdjacentFolderTrack(1);
      return;
    }
    await _runPlayerAction(
      () => ref.read(audioPlayerRepositoryProvider).skipNext(),
      'Could not go to the next track',
    );
  }

  Future<void> _playAdjacentFolderTrack(int offset) async {
    final currentIndex = _folderTracks.indexWhere(
      (track) => track.path == _currentPath,
    );
    final nextIndex = currentIndex + offset;
    if (currentIndex < 0 ||
        nextIndex < 0 ||
        nextIndex >= _folderTracks.length) {
      return;
    }
    await _playFolderTrack(_folderTracks[nextIndex]);
  }

  Future<void> _cycleRepeatMode() => _runPlayerAction(
    () => ref
        .read(audioPlayerRepositoryProvider)
        .setRepeatMode(_state.repeat.next),
    'Could not change repeat mode',
  );

  Future<void> _setPlaybackSpeed(double speed) => _runPlayerAction(
    () => ref.read(audioPlayerRepositoryProvider).setPlaybackSpeed(speed),
    'Could not change playback speed',
  );

  Future<void> _setVolume(double volume) => _runPlayerAction(
    () => ref.read(audioPlayerRepositoryProvider).setVolume(volume),
    'Could not change audio volume',
  );

  Future<void> _setMediaVolume(double volume) => _runPlayerAction(
    () => ref.read(audioPlayerRepositoryProvider).setMediaVolume(volume),
    'Could not change media volume',
  );

  Future<void> _showVolumeDialog() async {
    final repository = ref.read(audioPlayerRepositoryProvider);
    double mediaVolume;
    try {
      mediaVolume = await repository.getMediaVolume();
    } catch (error) {
      if (mounted) _showPlaybackError('Could not read media volume: $error');
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => _AudioVolumePanel(
        repository: repository,
        initialMediaVolume: mediaVolume,
        initialPlayerVolume: _state.volume,
        onSetMediaVolume: _setMediaVolume,
        onSetPlayerVolume: _setVolume,
        onError: (message) => _showPlaybackError(message),
      ),
    );
  }

  Future<void> _showPlaylistChooser() async {
    List<AudioPlaylist> playlists;
    try {
      playlists = await ref.read(audioPlayerRepositoryProvider).listPlaylists();
    } catch (error) {
      if (mounted) {
        _showPlaybackError('Could not load saved playlists: $error');
      }
      return;
    }
    if (!mounted) return;
    final selected = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.75,
        minChildSize: 0.25,
        maxChildSize: 0.92,
        shouldCloseOnMinExtent: true,
        builder: (sheetContext, scrollController) => SafeArea(
          child: ListView(
            controller: scrollController,
            children: [
              if (_mode == AudioPlayMode.playlist) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Text(
                    'Current playlist',
                    style: Theme.of(sheetContext).textTheme.titleMedium,
                  ),
                ),
                for (final track in _playlistTracks)
                  ListTile(
                    leading: Icon(
                      track.path == _currentPath
                          ? Icons.equalizer
                          : Icons.music_note,
                    ),
                    title: Text(track.title, maxLines: 1),
                    subtitle: Text(track.folder, maxLines: 1),
                    selected: track.path == _currentPath,
                    onTap: () => Navigator.pop(
                      sheetContext,
                      _AudioTrackChoice(track, useCurrentQueue: true),
                    ),
                  ),
                const Divider(),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  'Same folder',
                  style: Theme.of(sheetContext).textTheme.titleMedium,
                ),
              ),
              if (_folderTracks.isEmpty)
                const ListTile(title: Text('No other audio files found')),
              for (final track in _folderTracks)
                ListTile(
                  leading: Icon(
                    track.path == _currentPath
                        ? Icons.equalizer
                        : Icons.music_note,
                  ),
                  title: Text(track.title, maxLines: 1),
                  subtitle: Text(track.folder, maxLines: 1),
                  selected: track.path == _currentPath,
                  onTap: () => Navigator.pop(
                    sheetContext,
                    _AudioTrackChoice(track, useCurrentQueue: false),
                  ),
                ),
              const Divider(),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Text(
                  'Saved playlists',
                  style: Theme.of(sheetContext).textTheme.titleMedium,
                ),
              ),
              if (playlists.isEmpty)
                const ListTile(title: Text('No saved playlists')),
              for (final playlist in playlists)
                ListTile(
                  leading: const Icon(Icons.queue_music),
                  title: Text(playlist.name, maxLines: 1),
                  subtitle: Text('${playlist.trackPaths.length} tracks'),
                  onTap: () => Navigator.pop(sheetContext, playlist),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || selected == null) return;
    if (selected is _AudioTrackChoice) {
      if (selected.useCurrentQueue) {
        await _playCurrentQueueTrack(selected.track);
      } else {
        await _playFolderTrack(selected.track);
      }
    } else if (selected is AudioPlaylist) {
      await _playSavedPlaylist(selected);
    }
  }

  Future<void> _playCurrentQueueTrack(AudioTrack track) async {
    final mode = _mode;
    final queue = _activeQueue;
    if (mode == null || queue.isEmpty) return;
    final index = queue.indexWhere((item) => item.path == track.path);
    if (index < 0) return;
    try {
      await ref
          .read(audioPlayerRepositoryProvider)
          .play(queue, index, mode: mode.name);
    } catch (error) {
      if (mounted) _showPlaybackError('Could not play ${track.title}: $error');
    }
  }

  Future<void> _playFolderTrack(AudioTrack track) async {
    final repository = ref.read(audioPlayerRepositoryProvider);
    final mode = _mode == AudioPlayMode.singleTrack
        ? AudioPlayMode.singleTrack
        : AudioPlayMode.folder;
    final queue = mode == AudioPlayMode.singleTrack ? [track] : _folderTracks;
    final index = queue.indexWhere((item) => item.path == track.path);
    if (index < 0) return;
    try {
      await repository.play(queue, index, mode: mode.name);
      if (!mounted) return;
      setState(() {
        _mode = mode;
        _currentPlaylistName = null;
      });
    } catch (error) {
      if (mounted) _showPlaybackError('Could not play ${track.title}: $error');
    }
  }

  Future<void> _playSavedPlaylist(AudioPlaylist playlist) async {
    final repository = ref.read(audioPlayerRepositoryProvider);
    try {
      final tracks = await repository.tracksForPaths(playlist.trackPaths);
      if (!mounted) return;
      if (tracks.isEmpty) {
        _showPlaybackError('No available audio files in "${playlist.name}".');
        return;
      }
      if (tracks.length < playlist.trackPaths.length) {
        _showPlaybackError(
          'Some unavailable tracks were skipped in "${playlist.name}".',
        );
      }
      final currentIndex = tracks.indexWhere(
        (track) => track.path == _currentPath,
      );
      final startIndex = currentIndex < 0 ? 0 : currentIndex;
      final folderTracks = await _createFolderSnapshot(
        tracks[startIndex].path,
        repository,
        useInitialQueuePaths: false,
      );
      if (!mounted) return;
      final previousPlaylistTracks = _playlistTracks;
      final previousFolderTracks = _folderTracks;
      final previousFolderTracksFolderPath = _folderTracksFolderPath;
      final previousMode = _mode;
      final previousPlaylistName = _currentPlaylistName;
      setState(() {
        _playlistTracks = tracks;
        _folderTracks = folderTracks;
        _folderTracksFolderPath = File(tracks[startIndex].path).parent.path;
        _mode = AudioPlayMode.playlist;
        _currentPlaylistName = playlist.name;
      });
      try {
        await repository.play(
          tracks,
          startIndex,
          mode: AudioPlayMode.playlist.name,
        );
      } catch (_) {
        if (mounted) {
          setState(() {
            _playlistTracks = previousPlaylistTracks;
            _folderTracks = previousFolderTracks;
            _folderTracksFolderPath = previousFolderTracksFolderPath;
            _mode = previousMode;
            _currentPlaylistName = previousPlaylistName;
          });
        }
        rethrow;
      }
    } catch (error) {
      if (mounted) {
        _showPlaybackError('Could not play "${playlist.name}": $error');
      }
    }
  }

  Future<void> _seekTo(double milliseconds) => _runPlayerAction(
    () => ref.read(audioPlayerRepositoryProvider).seekTo(milliseconds.round()),
    'Could not seek in the current track',
  );

  Future<void> _runPlayerAction(
    Future<void> Function() action,
    String message,
  ) async {
    try {
      await action();
    } catch (error) {
      if (mounted) _showPlaybackError('$message: $error');
    }
  }

  void _showPlaybackError(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  AudioPlayMode _modeFromName(String mode) => switch (mode) {
    'singleTrack' => AudioPlayMode.singleTrack,
    'playlist' => AudioPlayMode.playlist,
    _ => AudioPlayMode.folder,
  };

  String _fileName(String path) =>
      path
          .split(RegExp(r'[/\\]'))
          .where((part) => part.isNotEmpty)
          .lastOrNull ??
      path;

  String _folderName(String path) {
    final parent = File(path).parent.path;
    return parent
            .split(RegExp(r'[/\\]'))
            .where((part) => part.isNotEmpty)
            .lastOrNull ??
        parent;
  }

  String _extension(String path) {
    final name = _fileName(path);
    final separator = name.lastIndexOf('.');
    return separator <= 0 ? '' : name.substring(separator).toLowerCase();
  }

  String _formatTime(int milliseconds) {
    final seconds = milliseconds ~/ 1000;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainingSeconds = seconds % 60;
    final twoDigits = remainingSeconds.toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:${minutes.toString().padLeft(2, '0')}:$twoDigits'
        : '$minutes:$twoDigits';
  }

  @override
  Widget build(BuildContext context) {
    final title = _state.title ?? _fileName(widget.path);
    final folder = _state.folder ?? _folderName(_state.path ?? widget.path);
    final duration = _state.durationMilliseconds;
    final position =
        _seekPreviewMilliseconds ?? _state.positionMilliseconds.toDouble();
    final total = _mode == AudioPlayMode.singleTrack
        ? 1
        : _state.queueLength > 0
        ? _state.queueLength
        : _folderTracks.length;
    final index = _mode == AudioPlayMode.singleTrack
        ? 1
        : (_state.queueIndex + 1).clamp(1, total == 0 ? 1 : total);
    final singleMode = _mode == AudioPlayMode.singleTrack;
    final singleTrackIndex = _folderTracks.indexWhere(
      (track) => track.path == _currentPath,
    );
    final canSkipNext = singleMode
        ? singleTrackIndex >= 0 && singleTrackIndex + 1 < _folderTracks.length
        : _state.queueIndex + 1 < total ||
              (_state.repeat == AudioRepeatMode.all && total > 0);
    final canSkipPrevious = singleMode ? singleTrackIndex > 0 : true;
    final accent = fileTypeColor(context, FileTypeColor.audio);

    return Scaffold(
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              top: 48,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 240,
                      height: 240,
                      child: _artworkBytes == null
                          ? Icon(
                              Icons.music_note_rounded,
                              size: 132,
                              color: accent,
                            )
                          : ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: Image.memory(
                                _artworkBytes!,
                                cacheWidth:
                                    (240 *
                                            MediaQuery.devicePixelRatioOf(
                                              context,
                                            ))
                                        .round(),
                                cacheHeight:
                                    (240 *
                                            MediaQuery.devicePixelRatioOf(
                                              context,
                                            ))
                                        .round(),
                                fit: BoxFit.contain,
                                errorBuilder: (_, _, _) => Icon(
                                  Icons.music_note_rounded,
                                  size: 132,
                                  color: accent,
                                ),
                              ),
                            ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '$index / $total',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 20),
                    SegmentedButton<AudioPlayMode>(
                      showSelectedIcon: false,
                      segments: [
                        const ButtonSegment(
                          value: AudioPlayMode.singleTrack,
                          label: Text('This audio'),
                        ),
                        const ButtonSegment(
                          value: AudioPlayMode.folder,
                          label: Text('All in folder'),
                        ),
                        if (_mode == AudioPlayMode.playlist)
                          const ButtonSegment(
                            value: AudioPlayMode.playlist,
                            label: Text('Playlist'),
                          ),
                      ],
                      selected: {_mode ?? AudioPlayMode.folder},
                      onSelectionChanged: _state.isLoading
                          ? null
                          : (selection) =>
                                unawaited(_changeMode(selection.first)),
                    ),
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        Text(_formatTime(position.round())),
                        const Spacer(),
                        Text(_formatTime(duration)),
                      ],
                    ),
                    Slider(
                      min: 0,
                      max: duration > 0 ? duration.toDouble() : 1,
                      value: duration > 0
                          ? position.clamp(0, duration.toDouble())
                          : 0,
                      onChangeStart: duration > 0
                          ? (_) => setState(
                              () => _seekPreviewMilliseconds = _state
                                  .positionMilliseconds
                                  .toDouble(),
                            )
                          : null,
                      onChanged: duration > 0
                          ? (value) =>
                                setState(() => _seekPreviewMilliseconds = value)
                          : null,
                      onChangeEnd: duration > 0
                          ? (value) {
                              setState(() => _seekPreviewMilliseconds = null);
                              unawaited(_seekTo(value));
                            }
                          : null,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: 'Previous',
                          onPressed: canSkipPrevious ? _skipPrevious : null,
                          icon: const Icon(Icons.skip_previous_rounded),
                          iconSize: 38,
                        ),
                        const SizedBox(width: 20),
                        IconButton.filled(
                          tooltip: _state.isPlaying ? 'Pause' : 'Play',
                          onPressed: _state.isLoading ? null : _togglePlayback,
                          icon: Icon(
                            _state.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                          ),
                          iconSize: 42,
                        ),
                        const SizedBox(width: 20),
                        IconButton(
                          tooltip: 'Next',
                          onPressed: canSkipNext ? _skipNext : null,
                          icon: const Icon(Icons.skip_next_rounded),
                          iconSize: 38,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        IconButton(
                          tooltip: _state.repeat.label,
                          onPressed: singleMode ? null : _cycleRepeatMode,
                          icon: Badge(
                            isLabelVisible:
                                _state.repeat == AudioRepeatMode.one,
                            label: const Text('1'),
                            child: Icon(
                              Icons.repeat,
                              color: _state.repeat == AudioRepeatMode.off
                                  ? null
                                  : Theme.of(context).colorScheme.primary,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: _currentPlaylistName == null
                              ? 'Playlist and same-folder tracks'
                              : 'Playlist: $_currentPlaylistName',
                          onPressed: _showPlaylistChooser,
                          icon: const Icon(Icons.queue_music),
                        ),
                        PopupMenuButton<double>(
                          tooltip: 'Playback speed',
                          initialValue: _state.playbackSpeed,
                          onSelected: (speed) =>
                              unawaited(_setPlaybackSpeed(speed)),
                          itemBuilder: (context) => [
                            for (final speed in const [
                              0.5,
                              0.75,
                              1.0,
                              1.25,
                              1.5,
                              2.0,
                            ])
                              PopupMenuItem(
                                value: speed,
                                child: Row(
                                  children: [
                                    SizedBox(
                                      width: 52,
                                      child: Text('${speed}x'),
                                    ),
                                    if (_state.playbackSpeed == speed)
                                      const Icon(Icons.check),
                                  ],
                                ),
                              ),
                          ],
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              '${_state.playbackSpeed}x',
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Volume',
                          onPressed: _showVolumeDialog,
                          icon: Icon(
                            _state.volume == 0
                                ? Icons.volume_off
                                : Icons.volume_up,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      height: 40,
                      child: Center(
                        child: _state.isLoading
                            ? const CircularProgressIndicator()
                            : const SizedBox.shrink(),
                      ),
                    ),
                    if (_loadError != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _loadError!,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                            DetectedContentRecoveryAction(
                              path: _currentPath ?? widget.path,
                              currentCategory: 'Audio',
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () =>
                    setState(() => _nameLayerVisible = !_nameLayerVisible),
                child: AnimatedBarVisibility(
                  visible: _nameLayerVisible,
                  height: 48,
                  child: ColoredBox(
                    color: Colors.grey.withValues(alpha: 0.72),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: 'Back',
                            onPressed: widget.onBack,
                            icon: const Icon(Icons.arrow_back),
                          ),
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                Text(
                                  folder,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AudioTrackChoice {
  const _AudioTrackChoice(this.track, {required this.useCurrentQueue});

  final AudioTrack track;
  final bool useCurrentQueue;
}

class _AudioVolumePanel extends StatefulWidget {
  const _AudioVolumePanel({
    required this.repository,
    required this.initialMediaVolume,
    required this.initialPlayerVolume,
    required this.onSetMediaVolume,
    required this.onSetPlayerVolume,
    required this.onError,
  });

  final AudioPlayerRepository repository;
  final double initialMediaVolume;
  final double initialPlayerVolume;
  final Future<void> Function(double) onSetMediaVolume;
  final Future<void> Function(double) onSetPlayerVolume;
  final ValueChanged<String> onError;

  @override
  State<_AudioVolumePanel> createState() => _AudioVolumePanelState();
}

class _AudioVolumePanelState extends State<_AudioVolumePanel> {
  static const _syncInterval = Duration(milliseconds: 350);

  late double _mediaVolume;
  late double _playerVolume;
  Timer? _syncTimer;
  bool _isReadingMediaVolume = false;
  int _pendingMediaVolumeWrites = 0;

  @override
  void initState() {
    super.initState();
    _mediaVolume = widget.initialMediaVolume;
    _playerVolume = widget.initialPlayerVolume.clamp(0.0, 1.0).toDouble();
    _syncTimer = Timer.periodic(
      _syncInterval,
      (_) => unawaited(_syncDeviceMediaVolume()),
    );
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    super.dispose();
  }

  Future<void> _syncDeviceMediaVolume() async {
    if (!mounted || _isReadingMediaVolume || _pendingMediaVolumeWrites > 0) {
      return;
    }
    _isReadingMediaVolume = true;
    try {
      final volume = await widget.repository.getMediaVolume();
      if (!mounted || (volume - _mediaVolume).abs() < 0.001) return;
      setState(() => _mediaVolume = volume.clamp(0.0, 1.0).toDouble());
    } catch (error) {
      _syncTimer?.cancel();
      if (mounted) {
        widget.onError('Could not sync device media volume: $error');
      }
    } finally {
      _isReadingMediaVolume = false;
    }
  }

  Future<void> _setMediaVolume(double volume) async {
    setState(() => _mediaVolume = volume);
    _pendingMediaVolumeWrites++;
    try {
      await widget.onSetMediaVolume(volume);
    } finally {
      _pendingMediaVolumeWrites--;
      if (_pendingMediaVolumeWrites == 0) {
        unawaited(_syncDeviceMediaVolume());
      }
    }
  }

  Future<void> _setPlayerVolume(double volume) async {
    setState(() => _playerVolume = volume);
    await widget.onSetPlayerVolume(volume);
  }

  Widget _volumeSlider({
    required IconData icon,
    required String title,
    required String subtitle,
    required double value,
    required ValueChanged<double> onChanged,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: Theme.of(context).textTheme.titleSmall),
                Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          Text('${(value * 100).round()}%'),
        ],
      ),
      SizedBox(
        height: 34,
        child: Slider(
          min: 0,
          max: 1,
          value: value.clamp(0.0, 1.0).toDouble(),
          onChanged: onChanged,
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Volume',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          const SizedBox(height: 12),
          _volumeSlider(
            icon: Icons.volume_up,
            title: 'Device media volume',
            subtitle: 'Shared with video playback',
            value: _mediaVolume,
            onChanged: (value) => unawaited(_setMediaVolume(value)),
          ),
          const SizedBox(height: 8),
          _volumeSlider(
            icon: Icons.graphic_eq,
            title: 'Player volume',
            subtitle: 'Relative to device media volume',
            value: _playerVolume,
            onChanged: (value) => unawaited(_setPlayerVolume(value)),
          ),
        ],
      ),
    ),
  );
}
