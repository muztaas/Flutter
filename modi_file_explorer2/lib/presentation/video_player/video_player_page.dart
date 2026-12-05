import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers/file_type_categories_provider.dart';
import '../../core/providers/video_providers.dart';
import '../../core/providers/file_content_provider.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/tabs/tabs_manager.dart';
import '../../domain/entities/video_file.dart';
import '../../domain/entities/video_library_scan.dart';
import '../../domain/entities/video_playlist.dart';
import '../../domain/entities/video_player_item.dart';
import '../../domain/entities/video_player_state.dart';
import '../../domain/repositories/video_player_repository.dart';
import '../common/marquee_text.dart';
import '../common/open_video_file.dart';
import '../common/detected_content_recovery.dart';
import '../common/content_sized_menu.dart';
import '../common/name_entry_dialog.dart';
import '../video/video_playlist_chooser.dart';
import '../video/video_playlist_page.dart';

const double _playlistPortraitWidthFactor = 0.5;
const double _playlistLandscapeWidthFactor = 0.4;
const double _playerBottomControlsPadding = 4;
const double _playerBottomActionRowHeight = 44;
const double _playerProgressRowHeight = 48;
const double _gestureIndicatorGap = 10;

const Duration _controlsHideDelay = Duration(seconds: 4);
const Duration _systemBarsHideDelay = Duration(seconds: 4);
const Duration _resumeMessageDuration = Duration(seconds: 5);
const Duration _resumeRewindOffset = Duration(seconds: 3);
const Duration _unlockHintDuration = Duration(seconds: 6);
const Duration _longPressSpeedDelay = Duration(seconds: 1);

class VideoPlayerPage extends ConsumerStatefulWidget {
  const VideoPlayerPage({
    super.key,
    required this.sessionId,
    required this.items,
    required this.initialIndex,
    this.videoLibrary,
    this.onPlaybackBegan,
    this.onPlaybackCompleted,
    this.onResumePosition,
    this.onSaveResumePosition,
    this.onResetResumePosition,
    this.onShowDetails,
    this.onRenameVideo,
    this.onDeleteVideo,
    this.playlist,
    this.resumePlaylistPosition = true,
    this.autoAdvanceOnCompletion = true,
  });

  final String sessionId;
  final List<VideoPlayerItem> items;
  final int initialIndex;
  final VideoLibraryScan? videoLibrary;
  final Future<void> Function(VideoPlayerItem item)? onPlaybackBegan;
  final Future<void> Function(VideoPlayerItem item)? onPlaybackCompleted;
  final Future<Duration> Function(VideoPlayerItem item)? onResumePosition;
  final Future<void> Function(VideoPlayerItem item, Duration position)?
  onSaveResumePosition;
  final Future<void> Function(VideoPlayerItem item)? onResetResumePosition;
  final Future<void> Function(VideoPlayerItem item)? onShowDetails;
  final Future<VideoPlayerItem?> Function(VideoPlayerItem item)? onRenameVideo;
  final Future<bool> Function(VideoPlayerItem item)? onDeleteVideo;
  final VideoPlaylist? playlist;
  final bool resumePlaylistPosition;
  final bool autoAdvanceOnCompletion;

  @override
  ConsumerState<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends ConsumerState<VideoPlayerPage>
    with WidgetsBindingObserver {
  late final VideoPlayerController _controller;
  late final List<VideoPlayerItem> _items;
  late int _currentIndex;
  StreamSubscription<VideoPlayerState>? _stateSubscription;
  Timer? _controlsTimer;
  Timer? _systemBarsTimer;
  Timer? _gestureIndicatorTimer;
  Timer? _resumeMessageTimer;
  Timer? _unlockHintTimer;
  Timer? _longPressSpeedTimer;
  Timer? _sleepTimer;
  Timer? _sleepCountdownTimer;
  Future<void>? _longPressSpeedTask;
  final Map<int, Offset> _activePointers = {};
  bool _orientationReady = false;
  bool _orientationTransitioning = false;
  bool _entryOrientationCaptured = false;
  bool _appIsBackgrounded = false;
  List<DeviceOrientation> _entryOrientations = const [];
  Orientation _entryDisplayOrientation = Orientation.portrait;
  bool _orientationRestored = false;
  bool _allowPop = false;
  bool _exitPending = false;
  bool _playbackMarked = false;
  bool _closing = false;
  bool _controlsVisible = true;
  bool _seekDragging = false;
  bool _popupOpen = false;
  bool _systemBarsVisible = true;
  _VideoAspectMode _aspectMode = _VideoAspectMode.fit;
  bool _manualOrientationOverride = false;
  bool _isMuted = false;
  bool _nightMode = false;
  double? _brightnessBeforeNightMode;
  bool _moreControlsExpanded = false;
  bool _shuffleEnabled = false;
  bool _playlistPanelOpen = false;
  bool _playlistChooserOpen = false;
  bool _hasExplicitPlaylist = false;
  late VideoPlaylist? _activePlaylist;
  bool _playlistFinished = false;
  bool _playlistStateSaved = false;
  bool _askToSavePlaylistWhenEndsOrClosed = false;
  bool _handlingVideoEnd = false;
  bool _abSeekPending = false;
  bool _sleepTimerFiring = false;
  bool _screenLocked = false;
  bool _unlockHintVisible = false;
  bool _longPressSpeedPending = false;
  bool _longPressSpeedTriggered = false;
  bool _expandedVideoName = false;
  bool _subtitleFallbackApplied = false;
  String? _lastSubtitleCueText;
  String? _preferredSubtitleTrackId;
  bool _resumeMessageShown = false;
  bool _startupResumePromptPending = false;
  String? _pendingSourcePath;
  String? _resumeMessage;
  Duration? _resumeMessagePosition;
  bool _resumeMessageStartedFromBeginning = false;
  bool _endPositionReset = false;
  bool _returnToVideoListAfterPlaying = true;
  bool _returningToVideoList = false;
  bool _lastObservedPlaying = false;
  bool _gestureVolumeBrightnessInitialized = false;
  bool _startVideoOnOpening = true;
  VideoPlayerOrientation _playerOrientation = VideoPlayerOrientation.landscape;
  bool _allowBackgroundAudio = false;
  bool _playNextVideoAutomatically = false;
  VideoPlaylistEndBehavior _playlistEndBehavior =
      VideoPlaylistEndBehavior.usePlayerSettings;
  VideoListPlaybackBehavior _listPlaybackBehavior =
      VideoListPlaybackBehavior.keepList;
  bool _backgroundAudioEnabled = false;
  VideoResumeMode _resumeMode = VideoResumeMode.yes;
  Duration? _resumeFromBeginningPosition;
  _VideoGesture? _videoGesture;
  String? _gestureIndicator;
  DateTime? _lastTapAt;
  int? _lastTapZone;
  DateTime _lastResumeSave = DateTime.now();
  Duration? _gestureSeekTarget;
  Duration _gestureSeekStart = Duration.zero;
  double _gestureLevel = 0;
  double _gestureLevelStart = 0;
  double _gesturePinchDistance = 0;
  double _gesturePinchScale = 1;
  double _gestureVerticalDelta = 0;
  double _gestureAreaHeight = 1;
  double _gestureAreaWidth = 1;
  bool _gestureLevelBrightness = false;
  late Offset _gestureStart;
  double _playbackSpeed = 1;
  double? _speedBeforeLongPress;
  _RepeatMode _repeatMode = _RepeatMode.off;
  _SleepTimerMode _sleepTimerMode = _SleepTimerMode.off;
  List<int> _queueOrder = [];
  late final List<int> _folderQueueOrder;
  List<int> _playlistOrder = [];
  String _playlistChooserFolderPath = '';
  Set<String> _playlistChooserSelectedPaths = {};
  Duration? _abPointA;
  Duration? _abPointB;
  DateTime? _sleepDeadline;
  Duration? _sleepInactivityDuration;
  final double _lastPlayerVolume = 1;
  Duration? _seekTarget;
  Duration _displayPosition = Duration.zero;
  final GlobalKey _sleepTimerButtonKey = GlobalKey();
  final GlobalKey _optionsButtonKey = GlobalKey();

  VideoPlayerItem get _currentItem => _items[_currentIndex];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_entryOrientationCaptured) return;
    _entryOrientationCaptured = true;
    _entryDisplayOrientation = MediaQuery.orientationOf(context);
    _entryOrientations = switch (_entryDisplayOrientation) {
      Orientation.portrait => const [DeviceOrientation.portraitUp],
      Orientation.landscape => const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _items = List<VideoPlayerItem>.of(widget.items);
    _currentIndex = widget.initialIndex.clamp(0, _items.length - 1);
    _activePlaylist = widget.playlist;
    _hasExplicitPlaylist = widget.playlist != null;
    _pendingSourcePath = _currentItem.path;
    _queueOrder = List<int>.generate(_items.length, (index) => index);
    _folderQueueOrder = List<int>.of(_queueOrder);
    _playlistOrder = widget.playlist == null ? [] : List<int>.of(_queueOrder);
    _controller = ref.read(videoPlayerControllerProvider(widget.sessionId));
    _stateSubscription = _controller.states.listen(_onPlayerState);
    SystemChrome.setSystemUIChangeCallback(_onSystemUiChanged);
    unawaited(_startPlayback());
  }

  Future<void> _startPlayback() async {
    try {
      final settingsController = ref.read(videoPageSettingsProvider.notifier);
      await settingsController.ready;
      final settings = ref.read(videoPageSettingsProvider);
      _startVideoOnOpening = settings.startVideoOnOpening;
      _allowBackgroundAudio = settings.allowBackgroundAudio;
      _playNextVideoAutomatically = settings.playNextVideoAutomatically;
      _playlistEndBehavior = settings.playlistEndBehavior;
      _listPlaybackBehavior = settings.listPlaybackBehavior;
      _askToSavePlaylistWhenEndsOrClosed =
          settings.askToSavePlaylistWhenEndsOrClosed;
      _returnToVideoListAfterPlaying = settings.returnToVideoListAfterPlaying;
      _resumeMode = settings.resumeMode;
      _playerOrientation = settings.playerOrientation;
      if (!await _waitForPlayerToBecomeVisible()) return;
      if (!mounted || _exitPending) return;
      if (_playerOrientation != VideoPlayerOrientation.defaultOrientation) {
        await _applyConfiguredOrientation();
      }
      if (!mounted) return;
      final savedPlaylist = _activePlaylist;
      final currentVideo = _currentItem.videoFile;
      final playlistPosition =
          savedPlaylist != null &&
              widget.resumePlaylistPosition &&
              currentVideo?.driveId == savedPlaylist.currentDriveId &&
              currentVideo?.relativePath == savedPlaylist.currentRelativePath
          ? Duration(milliseconds: savedPlaylist.positionMilliseconds)
          : Duration.zero;
      final savedPosition = playlistPosition > Duration.zero
          ? playlistPosition
          : await widget.onResumePosition?.call(_currentItem) ?? Duration.zero;
      final askToResume =
          _resumeMode == VideoResumeMode.askAtVideoStartup &&
          _shouldAskToResume(_currentItem, savedPosition);
      final resumePosition = _resumeMode == VideoResumeMode.no
          ? Duration.zero
          : _rewindResumePosition(savedPosition);
      _resumeFromBeginningPosition =
          _resumeMode == VideoResumeMode.no &&
              _shouldAskToResume(_currentItem, savedPosition)
          ? _rewindResumePosition(savedPosition)
          : null;
      if (_resumeMode == VideoResumeMode.no && savedPosition > Duration.zero) {
        await _resetPosition(_currentItem);
      }
      _startupResumePromptPending = askToResume;
      if (!mounted) return;
      await _controller.initialize(
        _currentItem,
        resumePosition: resumePosition,
        autoPlay: false,
      );
      await _waitForResumePosition(
        resumePosition,
        expectedPath: _currentItem.path,
      );
      if (!mounted) return;
      if (_playerOrientation == VideoPlayerOrientation.defaultOrientation) {
        final videoState = await _waitForVideoDimensions(
          expectedPath: _currentItem.path,
        );
        if (!mounted) return;
        await _applyConfiguredOrientation(videoState: videoState);
      }
      if (askToResume) {
        await WidgetsBinding.instance.endOfFrame;
        final shouldResume = await _askWhetherToResume(
          _currentItem,
          resumePosition,
        );
        if (!mounted) return;
        _startupResumePromptPending = false;
        if (shouldResume == null) return;
        _resumeMessageShown = true;
        if (!shouldResume) {
          await _resetPosition(_currentItem);
          await _controller.seek(Duration.zero);
        }
      }
      await _applyConfiguredPlayback();
      if (mounted) {
        setState(() {});
        _showControlsAndBars(resetTimers: true);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _orientationReady = true;
          _orientationTransitioning = false;
          _controlsVisible = true;
          _systemBarsVisible = true;
        });
        _cancelHideTimers();
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        _showMessage('Could not start video playback: $error');
      }
    }
  }

  Future<void> _onPlayerState(VideoPlayerState state) async {
    if (!mounted || _closing) return;
    final transitionedPath = state.currentPath;
    final pendingSourcePath = _pendingSourcePath;
    if (pendingSourcePath != null) {
      if (transitionedPath == pendingSourcePath || state.error != null) {
        _pendingSourcePath = null;
      } else {
        return;
      }
    }
    if (transitionedPath != null && transitionedPath != _currentItem.path) {
      final previousItem = _currentItem;
      final nextIndex = _items.indexWhere(
        (item) => item.path == transitionedPath,
      );
      if (nextIndex >= 0) {
        final onPlaybackCompleted = widget.onPlaybackCompleted;
        if (onPlaybackCompleted != null) {
          try {
            await onPlaybackCompleted(previousItem);
          } catch (error) {
            if (mounted) {
              _showMessage('Could not update video completion status: $error');
            }
          }
        }
        await _resetPosition(previousItem);
        if (!mounted || _closing) return;
        setState(() {
          _currentIndex = nextIndex;
          _playlistStateSaved = false;
          _resumeMessageShown = false;
          _playbackMarked = false;
          _handlingVideoEnd = false;
          _endPositionReset = false;
        });
      }
    }
    if (!state.isEnded) {
      _handlingVideoEnd = false;
      _endPositionReset = false;
    }
    if (state.selectedSubtitleTrackId != null) {
      _preferredSubtitleTrackId = state.selectedSubtitleTrackId;
    }
    if (state.subtitleTracks.isNotEmpty && !_subtitleFallbackApplied) {
      _subtitleFallbackApplied = true;
      _preferredSubtitleTrackId ??= state.subtitleTracks.first.id;
      if (state.selectedSubtitleTrackId == null) {
        unawaited(_toggleSubtitles());
      }
    }
    final subtitleCueChanged = state.subtitleCueText != _lastSubtitleCueText;
    _lastSubtitleCueText = state.subtitleCueText;
    if (_displayPosition != state.position) _playlistStateSaved = false;
    _displayPosition = state.position;
    if (_controlsVisible || subtitleCueChanged || state.error != null) {
      setState(() {
        if (state.error != null) {
          _controlsVisible = true;
          _systemBarsVisible = true;
        }
      });
    }
    if (state.error != null) {
      _cancelHideTimers();
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    if (state.isPlaying && !_playbackMarked) {
      _playbackMarked = true;
      final callback = widget.onPlaybackBegan;
      if (callback != null) {
        try {
          await callback(_currentItem);
        } catch (error) {
          if (mounted) _showMessage('Could not save playback history: $error');
        }
      }
    }
    if (state.isReady && !_resumeMessageShown) {
      final resumePosition = _resumeFromBeginningPosition;
      if (resumePosition != null) {
        _resumeFromBeginningPosition = null;
        _resumeMessageShown = true;
        _showResumeMessage(resumePosition, startedFromBeginning: true);
      }
    }
    if (state.resumedPosition > Duration.zero &&
        !_resumeMessageShown &&
        !_startupResumePromptPending) {
      _resumeMessageShown = true;
      _showResumeMessage(state.resumedPosition);
    }
    if (_lastObservedPlaying && !state.isPlaying && !state.isEnded) {
      unawaited(_savePosition(_currentItem, state.position));
    }
    _lastObservedPlaying = state.isPlaying;
    final now = DateTime.now();
    if (state.isPlaying &&
        now.difference(_lastResumeSave) >= const Duration(seconds: 10)) {
      _lastResumeSave = now;
      unawaited(_savePosition(_currentItem, state.position));
    }
    if (_abSeekPending &&
        _abPointA != null &&
        state.position <= _abPointA! + const Duration(milliseconds: 250)) {
      _abSeekPending = false;
    }
    final loopEnd = _abPointB;
    if (_abPointA != null &&
        loopEnd != null &&
        state.isPlaying &&
        state.position >= loopEnd &&
        !_abSeekPending) {
      _abSeekPending = true;
      unawaited(_seekToLoopStart());
    }
    if (state.isEnded && !_endPositionReset) {
      _endPositionReset = true;
      if (_expandedVideoName) {
        setState(() => _expandedVideoName = false);
      }
      final onPlaybackCompleted = widget.onPlaybackCompleted;
      if (onPlaybackCompleted != null) {
        try {
          await onPlaybackCompleted(_currentItem);
        } catch (error) {
          if (mounted) {
            _showMessage('Could not update video completion status: $error');
          }
        }
      }
      await _resetPosition(_currentItem);
      if (!mounted) return;
      if (_sleepTimerMode == _SleepTimerMode.currentVideoEnd) {
        _handlingVideoEnd = true;
        unawaited(_fireSleepTimer(videoEnded: true));
        return;
      }
      if (_handlingVideoEnd) return;
      _handlingVideoEnd = true;
      if (_returnToVideoListAfterPlaying && !_hasExplicitPlaylist) {
        _returnToVideoList();
        return;
      }
      if (!widget.autoAdvanceOnCompletion) {
        return;
      }
      if (_repeatMode == _RepeatMode.one) {
        unawaited(_replayCurrentAtEnd());
        return;
      }
      final nextIndex = _nextQueueIndex();
      if (_hasExplicitPlaylist &&
          _listPlaybackBehavior == VideoListPlaybackBehavior.removePlayed) {
        setState(() {
          _queueOrder.remove(_currentIndex);
          _playlistOrder.remove(_currentIndex);
        });
      }
      if (_repeatMode == _RepeatMode.all) {
        if (nextIndex == null || nextIndex == _currentIndex) {
          unawaited(_replayCurrentAtEnd());
        } else {
          unawaited(_playAt(nextIndex));
        }
        return;
      }
      if (_hasExplicitPlaylist && nextIndex == null && _playlistPanelOpen) {
        setState(() => _playlistPanelOpen = false);
      }
      final endBehavior = _hasExplicitPlaylist
          ? _playlistEndBehavior
          : VideoPlaylistEndBehavior.usePlayerSettings;
      final shouldAdvance = switch (endBehavior) {
        VideoPlaylistEndBehavior.usePlayerSettings =>
          _playNextVideoAutomatically,
        VideoPlaylistEndBehavior.playNextAutomatically ||
        VideoPlaylistEndBehavior.pauseAtNextStart => true,
        VideoPlaylistEndBehavior.pauseAtCurrentEnd => false,
      };
      if (shouldAdvance && nextIndex != null && nextIndex != _currentIndex) {
        final autoPlayOverride = switch (endBehavior) {
          VideoPlaylistEndBehavior.usePlayerSettings => null,
          VideoPlaylistEndBehavior.playNextAutomatically => true,
          VideoPlaylistEndBehavior.pauseAtCurrentEnd => null,
          VideoPlaylistEndBehavior.pauseAtNextStart => false,
        };
        unawaited(_playAt(nextIndex, autoPlayOverride: autoPlayOverride));
        return;
      }
      if (_hasExplicitPlaylist && nextIndex != null) return;
      if (_hasExplicitPlaylist && nextIndex == null) {
        _playlistFinished = true;
        _playlistStateSaved = false;
        await _persistPlaylistState(askToSave: true);
        if (!mounted) return;
      }
      if (_returnToVideoListAfterPlaying) _returnToVideoList();
    }
  }

  Future<void> _seekToLoopStart() async {
    final pointA = _abPointA;
    if (pointA == null) return;
    try {
      await _controller.seek(pointA);
    } catch (error) {
      _abSeekPending = false;
      if (mounted) _showMessage('Could not repeat the A-B section: $error');
    }
  }

  Future<void> _replayCurrentAtEnd() async {
    try {
      await _controller.seek(Duration.zero);
      _playbackMarked = false;
      await _controller.play();
    } catch (error) {
      if (mounted) _showMessage('Could not repeat this video: $error');
    }
  }

  Future<bool> _waitForPlayerToBecomeVisible() async {
    final animation = ModalRoute.of(context)?.animation;
    if (animation == null || animation.status == AnimationStatus.completed) {
      return true;
    }

    final completer = Completer<bool>();
    var transitionStarted = animation.status != AnimationStatus.dismissed;
    late final AnimationStatusListener listener;
    listener = (status) {
      if (status == AnimationStatus.forward ||
          status == AnimationStatus.reverse) {
        transitionStarted = true;
      }
      if (status == AnimationStatus.completed) {
        completer.complete(true);
      } else if (status == AnimationStatus.dismissed && transitionStarted) {
        completer.complete(false);
      }
    };
    animation.addStatusListener(listener);
    if (animation.status == AnimationStatus.completed) {
      animation.removeStatusListener(listener);
      return true;
    }
    try {
      return await completer.future;
    } finally {
      animation.removeStatusListener(listener);
    }
  }

  Future<VideoPlayerState> _waitForVideoDimensions({
    required String expectedPath,
  }) async {
    bool hasVideoDimensions(VideoPlayerState state) =>
        state.error != null ||
        (state.currentPath == expectedPath && state.hasVideoSize);

    final currentState = _controller.state;
    if (hasVideoDimensions(currentState)) return currentState;
    return _controller.states
        .firstWhere(hasVideoDimensions)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => _controller.state,
        );
  }

  Future<void> _applyConfiguredOrientation({
    VideoPlayerState? videoState,
  }) async {
    if (_exitPending || _appIsBackgrounded) return;
    if (_manualOrientationOverride) {
      if (mounted) setState(() => _orientationReady = true);
      return;
    }
    final Orientation targetOrientation;
    if (_playerOrientation == VideoPlayerOrientation.landscape) {
      targetOrientation = Orientation.landscape;
    } else if (_playerOrientation == VideoPlayerOrientation.portrait) {
      targetOrientation = Orientation.portrait;
    } else {
      final information = _currentItem.knownInformation;
      final hasVideoSize =
          videoState?.currentPath == _currentItem.path &&
          videoState?.hasVideoSize == true;
      final width = hasVideoSize ? videoState!.width : information?.width;
      final height = hasVideoSize ? videoState!.height : information?.height;
      if (width == null || height == null || width == height) {
        targetOrientation = MediaQuery.orientationOf(context);
      } else {
        final rotationDegrees = hasVideoSize
            ? videoState!.rotationDegrees
            : information!.rotationDegrees;
        final displayedWidth = rotationDegrees % 180 == 0 ? width : height;
        final displayedHeight = rotationDegrees % 180 == 0 ? height : width;
        targetOrientation = displayedWidth > displayedHeight
            ? Orientation.landscape
            : Orientation.portrait;
      }
    }
    final orientations = targetOrientation == Orientation.landscape
        ? const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : const [DeviceOrientation.portraitUp];
    if (MediaQuery.orientationOf(context) == targetOrientation) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      _orientationRestored = false;
      await SystemChrome.setPreferredOrientations(orientations);
      if (mounted && !_closing) {
        setState(() {
          _orientationReady = true;
          _orientationTransitioning = false;
        });
      }
      return;
    }
    if (mounted) setState(() => _orientationTransitioning = true);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _exitPending || _appIsBackgrounded) {
      if (mounted && _orientationTransitioning) {
        setState(() => _orientationTransitioning = false);
      }
      return;
    }
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _orientationRestored = false;
    await SystemChrome.setPreferredOrientations(orientations);
    await _waitForOrientation(targetOrientation);
    if (mounted && !_closing) {
      setState(() {
        _orientationReady = true;
        _orientationTransitioning = false;
      });
    }
  }

  Future<void> _waitForOrientation(Orientation orientation) async {
    final timeout = DateTime.now().add(const Duration(seconds: 2));
    while (mounted &&
        MediaQuery.orientationOf(context) != orientation &&
        DateTime.now().isBefore(timeout)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }

  Future<void> _playAt(
    int index, {
    bool saveCurrent = true,
    bool force = false,
    bool? autoPlayOverride,
  }) async {
    if (index < 0 ||
        index >= _items.length ||
        (!force && index == _currentIndex)) {
      return;
    }
    _clearResumeMessage();
    if (saveCurrent && !_controller.state.isEnded) {
      await _savePosition(_currentItem, _controller.state.position);
    }
    try {
      await _controller.pause();
    } catch (error) {
      if (mounted) _showMessage('Could not pause the current video: $error');
      return;
    }
    _onControlUsed();
    _pendingSourcePath = _items[index].path;
    setState(() {
      _currentIndex = index;
      _playlistFinished = false;
      _playlistStateSaved = false;
      _playbackMarked = false;
      _expandedVideoName = false;
      _orientationReady = false;
      _displayPosition = Duration.zero;
      _resumeMessageShown = false;
      _resumeFromBeginningPosition = null;
      _endPositionReset = false;
      _abPointA = null;
      _abPointB = null;
      _abSeekPending = false;
      _lastObservedPlaying = false;
      _lastResumeSave = DateTime.now();
      _subtitleFallbackApplied = false;
      _preferredSubtitleTrackId = null;
      _lastSubtitleCueText = null;
    });
    try {
      if (_playerOrientation != VideoPlayerOrientation.defaultOrientation) {
        await _applyConfiguredOrientation();
      }
      if (!mounted) return;
      final savedPosition =
          await widget.onResumePosition?.call(_currentItem) ?? Duration.zero;
      final askToResume =
          _resumeMode == VideoResumeMode.askAtVideoStartup &&
          _shouldAskToResume(_currentItem, savedPosition);
      final resumePosition = _resumeMode == VideoResumeMode.no
          ? Duration.zero
          : _rewindResumePosition(savedPosition);
      _resumeFromBeginningPosition =
          _resumeMode == VideoResumeMode.no &&
              _shouldAskToResume(_currentItem, savedPosition)
          ? _rewindResumePosition(savedPosition)
          : null;
      if (_resumeMode == VideoResumeMode.no && savedPosition > Duration.zero) {
        await _resetPosition(_currentItem);
      }
      _startupResumePromptPending = askToResume;
      if (!mounted) return;
      await _controller.setSource(
        _currentItem,
        resumePosition: resumePosition,
        autoPlay: false,
      );
      await _waitForResumePosition(
        resumePosition,
        expectedPath: _currentItem.path,
      );
      if (!mounted) return;
      if (_playerOrientation == VideoPlayerOrientation.defaultOrientation) {
        final videoState = await _waitForVideoDimensions(
          expectedPath: _currentItem.path,
        );
        if (!mounted) return;
        await _applyConfiguredOrientation(videoState: videoState);
      }
      if (askToResume) {
        await WidgetsBinding.instance.endOfFrame;
        final shouldResume = await _askWhetherToResume(
          _currentItem,
          resumePosition,
        );
        if (!mounted) return;
        _startupResumePromptPending = false;
        if (shouldResume == null) return;
        _resumeMessageShown = true;
        if (!shouldResume) {
          await _resetPosition(_currentItem);
          await _controller.seek(Duration.zero);
        }
      }
      await _applyConfiguredPlayback(autoPlayOverride: autoPlayOverride);
    } catch (error) {
      _pendingSourcePath = null;
      _startupResumePromptPending = false;
      if (mounted) {
        setState(() => _orientationTransitioning = false);
        await _showPlaybackFailure(
          'Could not play ${_currentItem.name}: $error',
          _currentItem.path,
        );
      }
    }
  }

  Future<void> playNext() async {
    final target = _queueTarget(1);
    if (target != null) await _playAt(target);
  }

  Future<void> playPrevious() async {
    final target = _queueTarget(-1);
    if (target != null) await _playAt(target);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _appIsBackgrounded = true;
      unawaited(_restoreEntryOrientation());
      if (!_backgroundAudioEnabled) unawaited(_controller.pause());
      unawaited(_saveCurrentPosition());
      unawaited(_persistPlaylistState(askToSave: false));
      _cancelHideTimers();
    } else if (state == AppLifecycleState.resumed && !_closing) {
      _appIsBackgrounded = false;
      _playlistStateSaved = false;
      _showControlsAndBars(resetTimers: true);
    }
  }

  Future<void> _toggleBackgroundAudio() async {
    if (_backgroundAudioEnabled) {
      try {
        await _controller.disableBackgroundPlayback();
        if (mounted) setState(() => _backgroundAudioEnabled = false);
      } catch (error) {
        if (mounted) _showMessage('Could not disable background audio: $error');
      }
      return;
    }
    if (!_allowBackgroundAudio) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: const Text('Enable background audio in Video settings.'),
            action: SnackBarAction(
              label: 'Settings',
              onPressed: () {
                Navigator.of(context, rootNavigator: true).pop();
                TabsManager.instance.openVideoTab();
                ref.read(videoPlayerSettingsRequestProvider.notifier).state++;
              },
            ),
          ),
        );
      return;
    }
    final queue = _queueOrder.map((index) => _items[index]).toList();
    final queueIndex = _queueOrder.indexOf(_currentIndex);
    try {
      await _controller.enableBackgroundPlayback(
        queue: queue,
        currentIndex: queueIndex < 0 ? 0 : queueIndex,
        position: _controller.state.position,
        shouldPlay: _controller.state.isPlaying,
        playNextAutomatically:
            widget.autoAdvanceOnCompletion && _backgroundPlayNextAutomatically,
        pauseAtNextStart: _backgroundPauseAtNextStart,
        speed: _playbackSpeed,
        volume: _isMuted ? 0 : _lastPlayerVolume,
      );
      if (mounted) setState(() => _backgroundAudioEnabled = true);
    } catch (error) {
      if (mounted) _showMessage('Could not enable background audio: $error');
    }
  }

  @override
  void dispose() {
    _closing = true;
    _cancelHideTimers();
    _gestureIndicatorTimer?.cancel();
    _unlockHintTimer?.cancel();
    _longPressSpeedTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepCountdownTimer?.cancel();
    _clearResumeMessage(updateState: false);
    if (!_endPositionReset) {
      unawaited(_savePosition(_currentItem, _controller.state.position));
    }
    SystemChrome.setSystemUIChangeCallback(null);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_stateSubscription?.cancel());
    unawaited(_controller.dispose());
    if (!_orientationRestored) {
      unawaited(_restoreEntryOrientation());
    }
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    super.dispose();
  }

  Future<void> _onSystemUiChanged(bool visible) async {
    if (!mounted || _closing) return;
    _systemBarsVisible = visible;
    if (visible) {
      _systemBarsTimer?.cancel();
      if (!_controlsVisible) {
        _systemBarsTimer = Timer(_systemBarsHideDelay, _hideSystemBars);
      }
    }
  }

  void _showControlsAndBars({required bool resetTimers}) {
    if (!mounted || _closing || _screenLocked) return;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    if (!_controlsVisible || !_systemBarsVisible) {
      setState(() {
        _controlsVisible = true;
        _systemBarsVisible = true;
      });
    }
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    if (resetTimers) _scheduleHideTimers();
  }

  void _toggleControls() {
    if (_screenLocked || _popupOpen || _seekDragging) return;
    if (_controlsVisible) {
      _hideControlsAndBars();
    } else {
      _showControlsAndBars(resetTimers: true);
    }
  }

  void _scheduleHideTimers() {
    if (_screenLocked || _popupOpen || _seekDragging) return;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    _controlsTimer = Timer(_controlsHideDelay, () {
      if (!mounted || _popupOpen || _seekDragging) return;
      if (_controlsVisible) _hideControlsAndBars();
    });
    _systemBarsTimer = Timer(_systemBarsHideDelay, _hideSystemBars);
  }

  void _hideControlsAndBars() {
    if (!mounted || _closing) return;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    setState(() {
      _controlsVisible = false;
      _systemBarsVisible = false;
    });
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  void _hideSystemBars() {
    if (!mounted || _closing || _popupOpen || _seekDragging) return;
    _systemBarsVisible = false;
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  void _cancelHideTimers() {
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
  }

  void _onControlUsed() {
    if (_screenLocked) return;
    _dismissExpandedVideoName();
    _showControlsAndBars(resetTimers: true);
  }

  void _dismissExpandedVideoName() {
    if (_expandedVideoName && mounted) {
      setState(() => _expandedVideoName = false);
    }
  }

  Future<void> _togglePlayback() async {
    if (_screenLocked) return;
    _onControlUsed();
    try {
      final state = _controller.state;
      if (state.isPlaying) {
        await _controller.pause();
      } else if (state.isReady) {
        if (state.isEnded || _atEnd(state)) {
          _endPositionReset = false;
          await _controller.seek(Duration.zero);
        }
        await _controller.play();
      }
    } catch (error) {
      if (mounted) _showMessage('Could not control playback: $error');
    }
  }

  Future<void> _jumpToStart() async {
    _onControlUsed();
    try {
      await _controller.seek(Duration.zero);
    } catch (error) {
      if (mounted) _showMessage('Could not seek to the start: $error');
    }
  }

  Future<void> _jumpToEnd() async {
    _onControlUsed();
    try {
      await _controller.pause();
      await _controller.seek(_controller.state.duration);
    } catch (error) {
      if (mounted) _showMessage('Could not seek to the end: $error');
    }
  }

  Future<void> _seekBy(Duration offset) async {
    final target = Duration(
      milliseconds:
          (_controller.state.position.inMilliseconds + offset.inMilliseconds)
              .clamp(0, _controller.state.duration.inMilliseconds)
              .toInt(),
    );
    try {
      await _controller.seek(target);
    } catch (error) {
      if (mounted) _showMessage('Could not seek in this video: $error');
    }
  }

  Future<void> _toggleMute() async {
    final nextMuted = !_isMuted;
    try {
      await _controller.setVolume(nextMuted ? 0 : _lastPlayerVolume);
      if (mounted) setState(() => _isMuted = nextMuted);
    } catch (error) {
      if (mounted) _showMessage('Could not change video mute: $error');
    }
  }

  void _setAspectMode(_VideoAspectMode mode) {
    if (_aspectMode == mode) return;
    setState(() => _aspectMode = mode);
    _showGestureIndicator(mode.label);
    _hideGestureIndicatorSoon();
  }

  void _cycleAspectMode() {
    final nextIndex =
        (_VideoAspectMode.values.indexOf(_aspectMode) + 1) %
        _VideoAspectMode.values.length;
    _setAspectMode(_VideoAspectMode.values[nextIndex]);
  }

  void _toggleFitFill() {
    _setAspectMode(
      _aspectMode == _VideoAspectMode.fit
          ? _VideoAspectMode.fill
          : _VideoAspectMode.fit,
    );
  }

  Future<void> _toggleNightMode() async {
    try {
      if (_nightMode) {
        final brightness = _brightnessBeforeNightMode;
        if (brightness != null) {
          await _controller.setWindowBrightness(brightness);
        }
        if (mounted) {
          setState(() {
            _nightMode = false;
            _brightnessBeforeNightMode = null;
          });
        }
        return;
      }

      final brightness = await _controller.getWindowBrightness();
      await _controller.setWindowBrightness(
        (brightness * 0.65).clamp(0.01, 1.0).toDouble(),
      );
      if (mounted) {
        setState(() {
          _brightnessBeforeNightMode = brightness;
          _nightMode = true;
        });
      }
    } catch (error) {
      if (mounted) _showMessage('Could not change Night mode: $error');
    }
  }

  void _toggleMoreControls() {
    setState(() => _moreControlsExpanded = !_moreControlsExpanded);
  }

  void _toggleShuffle() {
    final enabled = !_shuffleEnabled;
    final order = enabled
        ? List<int>.of(_queueOrder)
        : _hasExplicitPlaylist
        ? List<int>.of(_playlistOrder)
        : List<int>.of(_folderQueueOrder);
    if (enabled) {
      final currentPosition = order.indexOf(_currentIndex);
      if (currentPosition >= 0) order.removeAt(currentPosition);
      order.shuffle(math.Random());
      if (currentPosition >= 0) order.insert(0, _currentIndex);
    }
    setState(() {
      _shuffleEnabled = enabled;
      _queueOrder = order;
    });
    _showGestureIndicator(enabled ? 'Shuffle on' : 'Shuffle off');
    _hideGestureIndicatorSoon();
  }

  int? _queueTarget(int direction) {
    if (_queueOrder.isEmpty) return null;
    final currentPosition = _queueOrder.indexOf(_currentIndex);
    if (currentPosition < 0) {
      if (direction > 0) return _queueOrder.first;
      if (_repeatMode == _RepeatMode.all) return _queueOrder.last;
      return null;
    }
    var targetPosition = currentPosition + direction;
    if (targetPosition < 0 || targetPosition >= _queueOrder.length) {
      if (_repeatMode != _RepeatMode.all) return null;
      targetPosition = targetPosition < 0 ? _queueOrder.length - 1 : 0;
    }
    return _queueOrder[targetPosition];
  }

  int? _nextQueueIndex() => _queueTarget(1);

  List<VideoPlayerItem> _playlistPanelItems() => _hasExplicitPlaylist
      ? _queueOrder.map((index) => _items[index]).toList(growable: false)
      : [_currentItem];

  void _togglePlaylistPanel() {
    setState(() {
      _playlistPanelOpen = !_playlistPanelOpen;
      if (!_playlistPanelOpen) _playlistChooserOpen = false;
    });
    if (_playlistPanelOpen) _showControlsAndBars(resetTimers: true);
  }

  void _openPlaylistChooser() {
    final selectedPaths = <String>{};
    final currentVideo = _currentItem.videoFile;
    if (currentVideo != null) {
      selectedPaths.add(
        VideoPlaylistEntry(
          driveId: currentVideo.driveId,
          relativePath: currentVideo.relativePath,
        ).key,
      );
    }
    if (_hasExplicitPlaylist) {
      for (final index in _queueOrder) {
        final video = _items[index].videoFile;
        if (video != null) {
          selectedPaths.add(
            VideoPlaylistEntry(
              driveId: video.driveId,
              relativePath: video.relativePath,
            ).key,
          );
        }
      }
    }
    setState(() {
      _playlistChooserFolderPath =
          _currentItem.videoFile?.parentRelativePath ?? '';
      _playlistChooserSelectedPaths = selectedPaths;
      _playlistChooserOpen = true;
    });
  }

  void _closePlaylistPanel() {
    setState(() {
      _playlistPanelOpen = false;
      _playlistChooserOpen = false;
    });
  }

  void _closePlaylist() {
    unawaited(_closePlaylistAndSave());
  }

  Future<void> _closePlaylistAndSave() async {
    await _persistPlaylistState(askToSave: true);
    if (!mounted) return;
    setState(() {
      _hasExplicitPlaylist = false;
      _activePlaylist = null;
      _playlistOrder.clear();
      _queueOrder.clear();
      _shuffleEnabled = false;
      _playlistPanelOpen = false;
      _playlistChooserOpen = false;
    });
  }

  Future<void> _savePlaylistFromPanel() async {
    try {
      final entries = await _playlistEntries();
      if (!mounted || entries.isEmpty) return;
      final name = await showNameEntryDialog(
        context,
        title: 'Save playlist',
        initialName: _activePlaylist?.name ?? '',
      );
      if (!mounted || name == null) return;
      final repository = ref.read(videoPlaylistRepositoryProvider);
      final active = _activePlaylist;
      final currentVideo = _currentItem.videoFile;
      final position = _controller.state.position.inMilliseconds;
      final VideoPlaylist saved;
      if (active?.isTemporary == true) {
        await repository.save(
          active!.copyWith(
            name: name,
            videos: entries,
            isTemporary: false,
            currentDriveId: currentVideo?.driveId,
            currentRelativePath: currentVideo?.relativePath,
            clearCurrentVideo: currentVideo == null,
            positionMilliseconds: position,
          ),
        );
        saved = (await repository.list()).firstWhere(
          (playlist) => playlist.id == active.id,
        );
      } else {
        saved = await repository.create(
          name: name,
          videos: entries,
          currentDriveId: currentVideo?.driveId,
          currentRelativePath: currentVideo?.relativePath,
          positionMilliseconds: position,
        );
      }
      if (!mounted) return;
      _activePlaylist = saved;
      setState(() {
        _playlistStateSaved = false;
        if (!_hasExplicitPlaylist) {
          _hasExplicitPlaylist = true;
          _queueOrder = [_currentIndex];
          _playlistOrder = [_currentIndex];
        }
      });
      ref.invalidate(videoPlaylistsProvider);
      if (mounted) _showMessage('Playlist saved as "${saved.name}"');
    } catch (error) {
      if (mounted) _showMessage('Could not save playlist: $error');
    }
  }

  Future<List<VideoPlaylistEntry>> _playlistEntries() async {
    final orderedIndexes = _hasExplicitPlaylist
        ? _queueOrder
        : <int>[_currentIndex];
    final entries = <VideoPlaylistEntry>[];
    final seen = <String>{};
    for (final index in orderedIndexes) {
      final item = _items[index];
      VideoFile? video = item.videoFile;
      if (video == null) {
        final categories = ref.read(fileTypeCategoriesProvider);
        final extensions = categories
            .where((category) => category.name == 'Video')
            .expand((category) => category.extensions)
            .toSet();
        video = await ref.read(resolveVideoFileProvider)(
          path: item.path,
          extensions: extensions,
        );
      }
      if (video == null) {
        throw StateError('Could not locate "${item.name}" in storage.');
      }
      final entry = VideoPlaylistEntry(
        driveId: video.driveId,
        relativePath: video.relativePath,
      );
      if (seen.add(entry.key)) entries.add(entry);
    }
    return entries;
  }

  Future<void> _persistPlaylistState({required bool askToSave}) async {
    if (!_hasExplicitPlaylist || _playlistStateSaved) return;
    _playlistStateSaved = true;
    final repository = ref.read(videoPlaylistRepositoryProvider);
    try {
      final entries = await _playlistEntries();
      if (!mounted) return;
      final currentVideo = _currentItem.videoFile;
      final active = _activePlaylist;
      final position = _playlistFinished
          ? 0
          : _controller.state.position.inMilliseconds;
      final shouldAsk =
          askToSave &&
          entries.isNotEmpty &&
          _askToSavePlaylistWhenEndsOrClosed &&
          (active == null || active.isTemporary);
      if (shouldAsk) {
        final save = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(
              _playlistFinished ? 'Save finished playlist?' : 'Save playlist?',
            ),
            content: const Text('Would you like to keep this playlist?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Not now'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('Save'),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (save == true) {
          final name = await showNameEntryDialog(
            context,
            title: 'Save playlist',
            initialName: active?.name ?? '',
          );
          if (!mounted) return;
          if (name != null) {
            final VideoPlaylist saved;
            if (active?.isTemporary == true) {
              final renamed = await repository.rename(active!.id, name);
              saved = renamed.copyWith(
                name: renamed.name,
                videos: entries,
                isTemporary: false,
                currentDriveId:
                    currentVideo?.driveId ?? entries.firstOrNull?.driveId,
                currentRelativePath:
                    currentVideo?.relativePath ??
                    entries.firstOrNull?.relativePath,
                positionMilliseconds: position,
              );
              await repository.save(saved);
            } else {
              saved = await repository.create(
                name: name,
                videos: entries,
                currentDriveId:
                    currentVideo?.driveId ?? entries.firstOrNull?.driveId,
                currentRelativePath:
                    currentVideo?.relativePath ??
                    entries.firstOrNull?.relativePath,
                positionMilliseconds: position,
              );
            }
            _activePlaylist = saved;
            ref.invalidate(videoPlaylistsProvider);
            return;
          }
        }
      }
      if (_playlistFinished) {
        if (active?.isTemporary == true) {
          await repository.remove(active!.id);
        } else if (active != null) {
          await repository.save(
            active.copyWith(
              videos: entries,
              currentDriveId: entries.firstOrNull?.driveId,
              currentRelativePath: entries.firstOrNull?.relativePath,
              clearCurrentVideo: entries.isEmpty,
              positionMilliseconds: 0,
            ),
          );
        }
        ref.invalidate(videoPlaylistsProvider);
        return;
      }
      if (entries.isEmpty) {
        if (active?.isTemporary == true) {
          await repository.remove(active!.id);
        } else if (active != null) {
          await repository.save(
            active.copyWith(
              videos: const [],
              clearCurrentVideo: true,
              positionMilliseconds: 0,
            ),
          );
        }
        ref.invalidate(videoPlaylistsProvider);
        return;
      }
      final updated = VideoPlaylist(
        id: active?.id ?? '',
        name: active?.name ?? 'Temporary playlist',
        videos: entries,
        isTemporary: active?.isTemporary ?? true,
        currentDriveId: currentVideo?.driveId ?? entries.first.driveId,
        currentRelativePath:
            currentVideo?.relativePath ?? entries.first.relativePath,
        positionMilliseconds: position,
      );
      if (active == null) {
        _activePlaylist = await repository.create(
          name: updated.name,
          videos: updated.videos,
          isTemporary: true,
          currentDriveId: updated.currentDriveId,
          currentRelativePath: updated.currentRelativePath,
          positionMilliseconds: updated.positionMilliseconds,
        );
      } else {
        await repository.save(updated);
        _activePlaylist = updated;
      }
      ref.invalidate(videoPlaylistsProvider);
    } catch (error) {
      _playlistStateSaved = false;
      if (mounted) _showMessage('Could not save playlist state: $error');
    }
  }

  void _toggleChooserSelection(VideoFile video) {
    final key = VideoPlaylistEntry(
      driveId: video.driveId,
      relativePath: video.relativePath,
    ).key;
    setState(() {
      if (!_playlistChooserSelectedPaths.add(key)) {
        _playlistChooserSelectedPaths.remove(key);
      }
    });
  }

  void _applyChooserSelection() {
    final library = widget.videoLibrary;
    if (library == null) {
      _showMessage('The Video library is not available');
      return;
    }

    final indices = <int>[];
    final paths = <String>{};
    final oldQueue = _hasExplicitPlaylist
        ? List<int>.of(_queueOrder)
        : <int>[_currentIndex];
    final oldCurrentPosition = oldQueue.indexOf(_currentIndex);
    final currentVideo = _currentItem.videoFile;
    final currentKey = currentVideo == null
        ? null
        : VideoPlaylistEntry(
            driveId: currentVideo.driveId,
            relativePath: currentVideo.relativePath,
          ).key;
    void addItem(VideoPlayerItem item) {
      if (!paths.add(item.path)) return;
      var index = _items.indexWhere((candidate) => candidate.path == item.path);
      if (index < 0) {
        _items.add(item);
        index = _items.length - 1;
      }
      indices.add(index);
    }

    if (_hasExplicitPlaylist) {
      for (final index in _queueOrder) {
        final item = _items[index];
        final video = item.videoFile;
        final key = video == null
            ? null
            : VideoPlaylistEntry(
                driveId: video.driveId,
                relativePath: video.relativePath,
              ).key;
        if ((key == null && index == _currentIndex) ||
            (key != null && _playlistChooserSelectedPaths.contains(key))) {
          addItem(item);
        }
      }
    } else if (currentKey == null ||
        _playlistChooserSelectedPaths.contains(currentKey)) {
      addItem(_currentItem);
    }

    for (final selectedKey in _playlistChooserSelectedPaths) {
      final video = library.videos
          .where(
            (candidate) =>
                VideoPlaylistEntry(
                  driveId: candidate.driveId,
                  relativePath: candidate.relativePath,
                ).key ==
                selectedKey,
          )
          .firstOrNull;
      if (video == null) continue;
      final root = library.drive.path.replaceAll(RegExp(r'[\\/]+$'), '');
      addItem(
        VideoPlayerItem.fromVideoFile(
          video,
          absolutePath: '$root/${video.relativePath.replaceAll('\\', '/')}',
        ),
      );
    }

    final addsVideos = indices.any((index) => index != _currentIndex);
    final removesCurrent =
        oldQueue.contains(_currentIndex) && !indices.contains(_currentIndex);
    if (_hasExplicitPlaylist || addsVideos || removesCurrent) {
      setState(() {
        _playlistStateSaved = false;
        _hasExplicitPlaylist = true;
        _playlistOrder = List<int>.of(indices);
        _queueOrder = List<int>.of(indices);
        _shuffleEnabled = false;
        _playlistChooserOpen = false;
      });
      if (removesCurrent) {
        final nextIndex =
            oldCurrentPosition >= 0 && oldCurrentPosition < indices.length
            ? indices[oldCurrentPosition]
            : null;
        if (nextIndex == null) {
          unawaited(_pauseAfterPlaylistRemoval());
        } else {
          unawaited(_playAt(nextIndex, saveCurrent: false, force: true));
        }
      }
    } else {
      setState(() => _playlistChooserOpen = false);
    }
  }

  Future<void> _pauseAfterPlaylistRemoval() async {
    try {
      await _controller.pause();
    } catch (error) {
      if (mounted) _showMessage('Could not stop the video: $error');
    }
  }

  Future<void> _removePlaylistItem(VideoPlayerItem item) async {
    final itemIndex = _items.indexWhere(
      (candidate) => candidate.path == item.path,
    );
    if (itemIndex < 0) return;
    final isCurrent = itemIndex == _currentIndex;
    if (!_hasExplicitPlaylist && isCurrent) {
      setState(() {
        _playlistStateSaved = false;
        _hasExplicitPlaylist = true;
        _queueOrder.clear();
        _playlistOrder.clear();
      });
      try {
        await _controller.pause();
      } catch (error) {
        if (mounted) _showMessage('Could not stop the video: $error');
      }
      return;
    }

    final oldPosition = _queueOrder.indexOf(itemIndex);
    final nextQueue = List<int>.of(_queueOrder)..remove(itemIndex);
    final nextIndex =
        isCurrent && oldPosition >= 0 && oldPosition < nextQueue.length
        ? nextQueue[oldPosition]
        : null;
    setState(() {
      _playlistStateSaved = false;
      _queueOrder = nextQueue;
      _playlistOrder.remove(itemIndex);
      if (_queueOrder.isEmpty) _playlistPanelOpen = false;
    });
    if (!isCurrent) return;
    if (nextIndex != null) {
      await _playAt(nextIndex, saveCurrent: false, force: true);
      return;
    }
    await _pauseAfterPlaylistRemoval();
  }

  void _reorderPlaylist(int oldIndex, int newIndex) {
    if (!_hasExplicitPlaylist) return;
    setState(() {
      _playlistStateSaved = false;
      final moved = _queueOrder.removeAt(oldIndex);
      _queueOrder.insert(newIndex, moved);
      _playlistOrder = List<int>.of(_queueOrder);
      _shuffleEnabled = false;
    });
  }

  Widget _buildPlaylistChooser(
    VideoLibraryScan? library,
    VideoPageSettings settings,
    AppSettings? appSettings,
  ) {
    if (library == null || appSettings == null) {
      return Center(child: const Text('Video library is unavailable'));
    }
    final currentVideo = _currentItem.videoFile;
    return VideoPlaylistLibraryChooser(
      library: library,
      folderPath: _playlistChooserFolderPath,
      currentVideo: currentVideo == null
          ? null
          : VideoPlaylistEntry(
              driveId: currentVideo.driveId,
              relativePath: currentVideo.relativePath,
            ),
      selectedPaths: _playlistChooserSelectedPaths,
      settings: settings,
      appSettings: appSettings,
      onGoUp: () {
        final separator = _playlistChooserFolderPath.lastIndexOf('/');
        setState(
          () => _playlistChooserFolderPath = separator < 0
              ? ''
              : _playlistChooserFolderPath.substring(0, separator),
        );
      },
      onOpenFolder: (folder) =>
          setState(() => _playlistChooserFolderPath = folder.relativePath),
      onToggleVideo: _toggleChooserSelection,
    );
  }

  void _cycleRepeatMode() {
    setState(() {
      _repeatMode = _RepeatMode
          .values[(_repeatMode.index + 1) % _RepeatMode.values.length];
    });
    _showGestureIndicator('Repeat ${_repeatMode.label}');
    _hideGestureIndicatorSoon();
  }

  void _cycleAbLoop() {
    final position = _controller.state.position;
    if (_abPointA == null) {
      setState(() {
        _abPointA = position;
        _abPointB = null;
        _abSeekPending = false;
      });
      _showGestureIndicator('A set at ${_formatDuration(position)}');
    } else if (_abPointB == null) {
      if (position > _abPointA!) {
        setState(() => _abPointB = position);
        _showGestureIndicator(
          'B set at ${_formatDuration(position)} · tap to clear',
        );
      } else {
        _showMessage('Point B must be after point A');
      }
    } else {
      setState(() {
        _abPointA = null;
        _abPointB = null;
        _abSeekPending = false;
      });
      _showGestureIndicator('A-B loop cleared');
    }
    _hideGestureIndicatorSoon();
  }

  String get _sleepTimerDescription => switch (_sleepTimerMode) {
    _SleepTimerMode.off => 'Off',
    _SleepTimerMode.currentVideoEnd => 'Stop at video end',
    _SleepTimerMode.afterInactivity =>
      'Stop after ${_sleepInactivityDuration?.inMinutes ?? 0} min idle',
    _SleepTimerMode.afterDuration =>
      _sleepDeadline == null
          ? 'Stop after timer'
          : 'Remaining ${_formatDuration(_sleepRemaining)}',
  };
  Duration get _sleepRemaining {
    final remaining =
        _sleepDeadline?.difference(DateTime.now()) ?? Duration.zero;
    return remaining.isNegative ? Duration.zero : remaining;
  }

  Future<void> _openSleepTimerMenu() async {
    _popupOpen = true;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    final anchorContext = _sleepTimerButtonKey.currentContext;
    if (anchorContext == null) {
      _popupOpen = false;
      _scheduleHideTimers();
      return;
    }
    final selection = await showContentMenuFromPopupEntries<String>(
      context: context,
      anchorKey: _sleepTimerButtonKey,
      entries: [
        PopupMenuItem<String>(
          enabled: false,
          value: 'status',
          child: Text('Current: $_sleepTimerDescription'),
        ),
        const PopupMenuItem(value: 'off', child: Text('Off')),
        for (final minutes in [15, 30, 45, 60])
          PopupMenuItem(
            value: 'duration:$minutes',
            child: Text('Stop after $minutes minutes'),
          ),
        const PopupMenuItem(
          value: 'end',
          child: Text('Stop when this video ends'),
        ),
        for (final minutes in [5, 10, 15, 30])
          PopupMenuItem(
            value: 'idle:$minutes',
            child: Text('Stop after $minutes min without touch'),
          ),
      ],
    );
    _popupOpen = false;
    if (selection != null && mounted) _selectSleepTimer(selection);
    if (mounted) _showControlsAndBars(resetTimers: true);
  }

  void _selectSleepTimer(String selection) {
    if (selection == 'off') {
      _sleepTimer?.cancel();
      _sleepCountdownTimer?.cancel();
      setState(() {
        _sleepTimerMode = _SleepTimerMode.off;
        _sleepDeadline = null;
        _sleepInactivityDuration = null;
      });
    } else if (selection == 'end') {
      _sleepTimer?.cancel();
      _sleepCountdownTimer?.cancel();
      setState(() {
        _sleepTimerMode = _SleepTimerMode.currentVideoEnd;
        _sleepDeadline = null;
        _sleepInactivityDuration = null;
      });
    } else if (selection.startsWith('duration:')) {
      final minutes = int.parse(selection.substring('duration:'.length));
      _startTimedSleepTimer(Duration(minutes: minutes));
    } else if (selection.startsWith('idle:')) {
      final minutes = int.parse(selection.substring('idle:'.length));
      _sleepTimer?.cancel();
      _sleepCountdownTimer?.cancel();
      setState(() {
        _sleepTimerMode = _SleepTimerMode.afterInactivity;
        _sleepDeadline = null;
        _sleepInactivityDuration = Duration(minutes: minutes);
      });
      _resetInactivityTimer();
    }
  }

  void _startTimedSleepTimer(Duration duration) {
    _sleepTimer?.cancel();
    _sleepCountdownTimer?.cancel();
    final deadline = DateTime.now().add(duration);
    setState(() {
      _sleepTimerMode = _SleepTimerMode.afterDuration;
      _sleepDeadline = deadline;
      _sleepInactivityDuration = null;
    });
    _sleepTimer = Timer(duration, () => unawaited(_fireSleepTimer()));
    _sleepCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  void _resetInactivityTimer() {
    if (_sleepTimerMode != _SleepTimerMode.afterInactivity) return;
    _sleepTimer?.cancel();
    final duration = _sleepInactivityDuration;
    if (duration == null) return;
    _sleepTimer = Timer(duration, () => unawaited(_fireSleepTimer()));
  }

  void _notePlayerTouch() {
    if (_sleepTimerMode == _SleepTimerMode.afterInactivity) {
      _resetInactivityTimer();
    }
  }

  Future<void> _fireSleepTimer({bool videoEnded = false}) async {
    if (_sleepTimerFiring || _sleepTimerMode == _SleepTimerMode.off) return;
    _sleepTimerFiring = true;
    _sleepTimer?.cancel();
    _sleepCountdownTimer?.cancel();
    if (mounted) {
      setState(() {
        _sleepTimerMode = _SleepTimerMode.off;
        _sleepDeadline = null;
        _sleepInactivityDuration = null;
      });
    }
    try {
      if (!videoEnded && !_isMuted) {
        for (var step = 1; step <= 10; step++) {
          await _controller.setVolume(1 - step / 10);
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (!mounted || _closing) return;
        }
      }
      await _controller.pause();
      await _controller.setVolume(_isMuted ? 0 : _lastPlayerVolume);
      if (mounted) _showMessage('Sleep timer stopped playback');
      if (videoEnded && _returnToVideoListAfterPlaying) {
        _returnToVideoList();
      }
    } catch (error) {
      try {
        await _controller.setVolume(_isMuted ? 0 : _lastPlayerVolume);
      } catch (restoreError) {
        if (mounted) {
          _showMessage(
            'Could not restore volume after the sleep timer: $restoreError',
          );
        }
      }
      if (mounted) {
        _showMessage('Could not stop playback with the timer: $error');
      }
    } finally {
      _sleepTimerFiring = false;
    }
  }

  Future<void> _toggleOrientation() async {
    if (_screenLocked) return;
    final targetOrientation =
        MediaQuery.orientationOf(context) == Orientation.portrait
        ? Orientation.landscape
        : Orientation.portrait;
    final orientations = targetOrientation == Orientation.landscape
        ? const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]
        : const [DeviceOrientation.portraitUp];
    _manualOrientationOverride = true;
    setState(() => _orientationTransitioning = true);
    await WidgetsBinding.instance.endOfFrame;
    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      _orientationRestored = false;
      await SystemChrome.setPreferredOrientations(orientations);
      await _waitForOrientation(targetOrientation);
      if (mounted && !_closing) {
        setState(() => _orientationTransitioning = false);
        _showControlsAndBars(resetTimers: true);
      }
    } catch (error) {
      _manualOrientationOverride = false;
      if (mounted) {
        setState(() => _orientationTransitioning = false);
        _showMessage('Could not change video orientation: $error');
      }
    }
  }

  void _toggleScreenLock() {
    if (_screenLocked) return;
    _cancelHideTimers();
    setState(() {
      _screenLocked = true;
      _unlockHintVisible = false;
      _controlsVisible = false;
      _systemBarsVisible = false;
    });
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  void _showUnlockHint() {
    if (!_screenLocked) return;
    _unlockHintTimer?.cancel();
    setState(() => _unlockHintVisible = true);
    _unlockHintTimer = Timer(_unlockHintDuration, () {
      if (mounted) setState(() => _unlockHintVisible = false);
    });
  }

  void _unlockScreen() {
    if (!_screenLocked) return;
    _unlockHintTimer?.cancel();
    setState(() {
      _screenLocked = false;
      _unlockHintVisible = false;
      _controlsVisible = true;
      _systemBarsVisible = true;
    });
    _showControlsAndBars(resetTimers: true);
  }

  void _beginSeek(double _) {
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    setState(() {
      _seekDragging = true;
      _seekTarget = _displayPosition;
    });
  }

  void _updateSeek(double value) {
    setState(() {
      _seekTarget = Duration(milliseconds: value.round());
    });
  }

  Future<void> _commitSeek(double value) async {
    final target = Duration(milliseconds: value.round());
    setState(() {
      _seekDragging = false;
      _seekTarget = null;
      _displayPosition = target;
    });
    try {
      await _controller.seek(target);
    } catch (error) {
      if (mounted) _showMessage('Could not seek in this video: $error');
    } finally {
      if (mounted) _scheduleHideTimers();
    }
  }

  Future<void> _openSpeedMenu() async {
    _onControlUsed();
    _popupOpen = true;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    final buttonContext = _speedButtonKey.currentContext;
    if (buttonContext == null) {
      _popupOpen = false;
      _scheduleHideTimers();
      return;
    }
    final selected = await showContentMenuFromPopupEntries<double>(
      context: context,
      anchorKey: _speedButtonKey,
      entries: [
        for (final speed in videoPlaybackSpeedOptions)
          PopupMenuItem<double>(
            value: speed,
            child: Row(
              children: [
                SizedBox(
                  width: 28,
                  child: speed == _playbackSpeed
                      ? const Icon(Icons.check, size: 20)
                      : null,
                ),
                Text(_speedLabel(speed)),
              ],
            ),
          ),
      ],
    );
    _popupOpen = false;
    if (selected != null && mounted) {
      try {
        await _controller.setSpeed(selected);
        if (mounted) setState(() => _playbackSpeed = selected);
      } catch (error) {
        if (mounted) _showMessage('Could not change playback speed: $error');
      }
    }
    if (mounted) {
      _showControlsAndBars(resetTimers: true);
    }
  }

  Future<void> _openOptionsMenu() async {
    _popupOpen = true;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    if (_optionsButtonKey.currentContext == null) {
      _popupOpen = false;
      _scheduleHideTimers();
      return;
    }
    final selection = await showContentMenuFromPopupEntries<String>(
      context: context,
      anchorKey: _optionsButtonKey,
      entries: const [
        PopupMenuItem(value: 'details', child: Text('Details')),
        PopupMenuItem(value: 'rename', child: Text('Rename')),
        PopupMenuItem(value: 'delete', child: Text('Delete')),
        PopupMenuItem(value: 'screenshot', child: Text('Screenshot')),
      ],
    );
    _popupOpen = false;
    if (!mounted) return;
    switch (selection) {
      case 'details':
        final callback = widget.onShowDetails;
        if (callback == null) {
          _showMessage('Video details are unavailable here');
        } else {
          try {
            await callback(_currentItem);
          } catch (error) {
            if (mounted) _showMessage('Could not show video details: $error');
          }
        }
      case 'rename':
        await _renameCurrentVideo();
      case 'delete':
        await _deleteCurrentVideo();
      case 'screenshot':
        await _captureScreenshot();
      case null:
        break;
      default:
        break;
    }
    if (mounted && !_closing) _showControlsAndBars(resetTimers: true);
  }

  Future<void> _toggleSubtitles() async {
    final tracks = _controller.state.subtitleTracks;
    if (tracks.isEmpty) return;
    final selectedTrackId = _controller.state.selectedSubtitleTrackId;
    final trackId = selectedTrackId == null
        ? _preferredSubtitleTrackId ?? tracks.first.id
        : null;
    try {
      await _controller.selectSubtitleTrack(trackId);
      if (trackId != null) _preferredSubtitleTrackId = trackId;
    } catch (error) {
      if (mounted) _showMessage('Could not change captions: $error');
    }
  }

  Future<void> _chooseSubtitleTrack() async {
    final tracks = _controller.state.subtitleTracks;
    if (tracks.length < 2) return;
    _popupOpen = true;
    _controlsTimer?.cancel();
    _systemBarsTimer?.cancel();
    final selectedTrackId = await showDialog<String?>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Captions'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final track in tracks)
              ListTile(
                dense: true,
                leading: Icon(
                  track.id == _controller.state.selectedSubtitleTrackId
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                ),
                title: Text(track.label),
                subtitle: track.language == null ? null : Text(track.language!),
                onTap: () => Navigator.pop(dialogContext, track.id),
              ),
            ListTile(
              dense: true,
              leading: Icon(
                _controller.state.selectedSubtitleTrackId == null
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
              ),
              title: const Text('Off'),
              onTap: () => Navigator.pop(dialogContext, ''),
            ),
          ],
        ),
      ),
    );
    _popupOpen = false;
    if (!mounted) return;
    if (selectedTrackId != null) {
      final trackId = selectedTrackId.isEmpty ? null : selectedTrackId;
      try {
        await _controller.selectSubtitleTrack(trackId);
        _preferredSubtitleTrackId = trackId ?? _preferredSubtitleTrackId;
      } catch (error) {
        if (mounted) _showMessage('Could not change captions: $error');
      }
    }
    if (mounted && !_closing) _showControlsAndBars(resetTimers: true);
  }

  Future<void> _captureScreenshot() async {
    try {
      final fileName = await _controller.captureCurrentFrame(
        videoName: _currentItem.name,
        position: _controller.state.position,
      );
      if (mounted) _showMessage('Screenshot saved: $fileName');
    } catch (error) {
      if (mounted) _showMessage('Could not capture screenshot: $error');
    }
  }

  Future<void> _renameCurrentVideo() async {
    final callback = widget.onRenameVideo;
    if (callback == null) {
      _showMessage('Video rename is unavailable here');
      return;
    }
    final currentPosition = _controller.state.position;
    final wasPlaying = _controller.state.isPlaying;
    try {
      final renamedItem = await callback(_currentItem);
      if (renamedItem == null || !mounted) return;
      await _controller.pause();
      _pendingSourcePath = renamedItem.path;
      setState(() => _items[_currentIndex] = renamedItem);
      _subtitleFallbackApplied = false;
      _preferredSubtitleTrackId = null;
      _lastSubtitleCueText = null;
      await _controller.setSource(
        renamedItem,
        resumePosition: currentPosition,
        autoPlay: wasPlaying,
      );
      await _waitForResumePosition(
        currentPosition,
        expectedPath: renamedItem.path,
      );
      if (mounted && wasPlaying) await _controller.play();
    } catch (error) {
      _pendingSourcePath = null;
      if (mounted) _showMessage('Could not rename this video: $error');
    }
  }

  Future<void> _deleteCurrentVideo() async {
    final callback = widget.onDeleteVideo;
    if (callback == null) {
      _showMessage('Video deletion is unavailable here');
      return;
    }
    final wasPlaying = _controller.state.isPlaying;
    if (wasPlaying) {
      try {
        await _controller.pause();
      } catch (error) {
        if (mounted) _showMessage('Could not pause before deleting: $error');
        return;
      }
    }
    final bool deleted;
    try {
      deleted = await callback(_currentItem);
    } catch (error) {
      if (mounted && wasPlaying) {
        try {
          await _controller.play();
        } catch (resumeError) {
          if (mounted) {
            _showMessage('Could not resume playback: $resumeError');
          }
        }
      }
      if (mounted) _showMessage('Could not delete this video: $error');
      return;
    }
    if (!deleted || !mounted) {
      if (mounted && wasPlaying) {
        try {
          await _controller.play();
        } catch (error) {
          if (mounted) _showMessage('Could not resume playback: $error');
        }
      }
      return;
    }
    final deletedIndex = _currentIndex;
    final nextIndex = _queueTarget(1);
    if (nextIndex == null ||
        (_hasExplicitPlaylist && _queueOrder.length <= 1) ||
        _items.length == 1) {
      _returnToVideoList();
      return;
    }
    final updatedQueue = _queueOrder
        .where((index) => index != deletedIndex)
        .map((index) => index > deletedIndex ? index - 1 : index)
        .toList();
    final adjustedNextIndex = nextIndex > deletedIndex
        ? nextIndex - 1
        : nextIndex;
    final updatedFolderQueue = _folderQueueOrder
        .where((index) => index != deletedIndex)
        .map((index) => index > deletedIndex ? index - 1 : index)
        .toList();
    setState(() {
      _items.removeAt(deletedIndex);
      _queueOrder = updatedQueue;
      _playlistOrder = _playlistOrder
          .where((index) => index != deletedIndex)
          .map((index) => index > deletedIndex ? index - 1 : index)
          .toList();
      _folderQueueOrder
        ..clear()
        ..addAll(updatedFolderQueue);
      _currentIndex = adjustedNextIndex;
    });
    await _playAt(adjustedNextIndex, saveCurrent: false, force: true);
  }

  Future<void> _openWithAnotherApp() async {
    await openVideoFile(
      context,
      ref,
      path: _currentItem.path,
      name: _currentItem.name,
      excludeBuiltIn: true,
    );
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showPlaybackFailure(String message, String path) async {
    try {
      final detected = await ref.read(sniffFileContentProvider)(path);
      if (!mounted) return;
      final recoveryCategory = detected.isKnown && detected.category != 'Video'
          ? detected.category
          : null;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(message),
            action: recoveryCategory == null
                ? null
                : SnackBarAction(
                    label: 'Open as ${detected.name}',
                    onPressed: () =>
                        openDetectedContent(context, ref, path, detected),
                  ),
          ),
        );
    } catch (error) {
      if (mounted) _showMessage('$message (content check failed: $error)');
    }
  }

  Future<void> _savePosition(VideoPlayerItem item, Duration position) async {
    try {
      await widget.onSaveResumePosition?.call(item, position);
    } catch (error) {
      debugPrint('Could not save video resume position: $error');
    }
  }

  Future<void> _saveCurrentPosition() =>
      _savePosition(_currentItem, _controller.state.position);

  Future<void> _resetPosition(VideoPlayerItem item) async {
    try {
      await widget.onResetResumePosition?.call(item);
    } catch (error) {
      debugPrint('Could not reset video resume position: $error');
    }
  }

  bool _shouldAskToResume(VideoPlayerItem item, Duration position) {
    if (position <= Duration.zero) return false;
    final duration = item.knownInformation?.durationMilliseconds;
    return duration == null ||
        duration <= 0 ||
        position.inMilliseconds < duration;
  }

  Duration _rewindResumePosition(Duration position) {
    final rewoundPosition = position - _resumeRewindOffset;
    return rewoundPosition.isNegative ? Duration.zero : rewoundPosition;
  }

  Future<void> _waitForResumePosition(
    Duration position, {
    required String expectedPath,
  }) async {
    bool isAtResumePosition(VideoPlayerState state) =>
        state.error != null ||
        (state.currentPath == expectedPath &&
            state.isReady &&
            state.position >= position - const Duration(milliseconds: 500));

    final currentState = _controller.state;
    final readyState = isAtResumePosition(currentState)
        ? currentState
        : await _controller.states
              .firstWhere(isAtResumePosition)
              .timeout(const Duration(seconds: 10));
    final error = readyState.error;
    if (error != null) {
      throw StateError(error);
    }
  }

  bool get _backgroundPlayNextAutomatically {
    if (!_hasExplicitPlaylist ||
        _playlistEndBehavior == VideoPlaylistEndBehavior.usePlayerSettings) {
      return widget.autoAdvanceOnCompletion &&
          _playNextVideoAutomatically &&
          (_hasExplicitPlaylist || !_returnToVideoListAfterPlaying);
    }
    return _playlistEndBehavior != VideoPlaylistEndBehavior.pauseAtCurrentEnd;
  }

  bool get _backgroundPauseAtNextStart {
    if (!_hasExplicitPlaylist) return false;
    return switch (_playlistEndBehavior) {
      VideoPlaylistEndBehavior.usePlayerSettings =>
        _playNextVideoAutomatically && !_startVideoOnOpening,
      VideoPlaylistEndBehavior.playNextAutomatically ||
      VideoPlaylistEndBehavior.pauseAtCurrentEnd => false,
      VideoPlaylistEndBehavior.pauseAtNextStart => true,
    };
  }

  Future<void> _applyConfiguredPlayback({bool? autoPlayOverride}) async {
    if (!(autoPlayOverride ?? _startVideoOnOpening)) {
      await _controller.pause();
      return;
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      await _controller.play();
      final currentState = _controller.state;
      if (currentState.error != null) {
        throw StateError(currentState.error!);
      }
      if (currentState.isPlaying) return;

      try {
        final startedState = await _controller.states
            .firstWhere((state) => state.isPlaying || state.error != null)
            .timeout(const Duration(seconds: 3));
        if (startedState.error != null) {
          throw StateError(startedState.error!);
        }
        return;
      } on TimeoutException {
        if (attempt == 1) rethrow;
      }
    }
  }

  Future<bool?> _askWhetherToResume(
    VideoPlayerItem item,
    Duration position,
  ) async {
    if (!mounted) return null;
    final shouldResume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ResumeStartupDialog(
        videoName: item.name,
        position: _formatDuration(position),
      ),
    );
    return mounted ? shouldResume : null;
  }

  void _returnToVideoList() {
    if (_returningToVideoList || !mounted || _closing) return;
    _returningToVideoList = true;
    unawaited(_popAfterRestoringOrientation());
  }

  void _onPopInvoked(bool didPop) {
    if (didPop) return;
    if (_playlistPanelOpen) {
      _closePlaylistPanel();
      return;
    }
    if (_screenLocked) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('Screen is locked')));
      return;
    }
    unawaited(_popAfterRestoringOrientation());
  }

  void _handlePlayerBackPressed() {
    if (_playlistPanelOpen) {
      _closePlaylistPanel();
      return;
    }
    unawaited(_popAfterRestoringOrientation());
  }

  Future<void> _popAfterRestoringOrientation() async {
    if (_exitPending || !mounted || _closing) return;
    _exitPending = true;
    try {
      await _persistPlaylistState(askToSave: true);
      if (!mounted) return;
      setState(() => _orientationTransitioning = true);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await _restoreEntryOrientation();
      await _waitForOrientation(_entryDisplayOrientation);
      if (!mounted) return;
      setState(() => _allowPop = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      _exitPending = false;
      if (mounted) {
        setState(() => _orientationTransitioning = false);
        _showMessage('Could not restore page orientation: $error');
      }
    }
  }

  Future<void> _restoreEntryOrientation() async {
    if (_orientationRestored) return;
    await SystemChrome.setPreferredOrientations(_entryOrientations);
    _orientationRestored = true;
  }

  void _showResumeMessage(
    Duration position, {
    bool startedFromBeginning = false,
  }) {
    _clearResumeMessage(updateState: false);
    setState(() {
      _resumeMessagePosition = position;
      _resumeMessageStartedFromBeginning = startedFromBeginning;
      _resumeMessage = startedFromBeginning
          ? 'Started at 0:00 · resume at ${_formatDuration(position)}?'
          : 'Resumed at ${_formatDuration(position)}';
    });
    _resumeMessageTimer = Timer(_resumeMessageDuration, () {
      _clearResumeMessage();
    });
  }

  Widget _buildResumeMessage(String message, TextScaler scaler) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xD9202732),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: scaler.scale(13),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 4),
            TextButton(
              onPressed: () {
                final position = _resumeMessagePosition;
                if (position == null) return;
                final startedFromBeginning = _resumeMessageStartedFromBeginning;
                _clearResumeMessage();
                _onControlUsed();
                if (startedFromBeginning) {
                  unawaited(_resumeFromSavedPosition(position));
                } else {
                  unawaited(_startOver());
                }
              },
              style: TextButton.styleFrom(
                foregroundColor: theme.colorScheme.primary,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                _resumeMessageStartedFromBeginning ? 'Resume' : 'Start over',
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: scaler.scale(13),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _resumeFromSavedPosition(Duration position) async {
    try {
      await _controller.seek(position);
      await _savePosition(_currentItem, position);
      await _controller.play();
    } catch (error) {
      if (mounted) _showMessage('Could not resume this video: $error');
    }
  }

  Future<void> _startOver() async {
    try {
      await _controller.seek(Duration.zero);
      await _resetPosition(_currentItem);
    } catch (error) {
      if (mounted) _showMessage('Could not restart this video: $error');
    }
  }

  void _clearResumeMessage({bool updateState = true}) {
    _resumeMessageTimer?.cancel();
    _resumeMessageTimer = null;
    if (_resumeMessage == null) return;
    _resumeMessage = null;
    _resumeMessagePosition = null;
    _resumeMessageStartedFromBeginning = false;
    if (updateState && mounted) setState(() {});
  }

  void _showGestureIndicator(String message) {
    _gestureIndicatorTimer?.cancel();
    setState(() => _gestureIndicator = message);
  }

  void _hideGestureIndicatorSoon() {
    _gestureIndicatorTimer?.cancel();
    _gestureIndicatorTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) setState(() => _gestureIndicator = null);
    });
  }

  Future<void> _applyLongPressSpeed(int pointer) async {
    final previousSpeed = _playbackSpeed;
    final speed = ref.read(videoPageSettingsProvider).longPressPlaybackSpeed;
    try {
      await _controller.setSpeed(speed);
    } catch (error) {
      _longPressSpeedPending = false;
      if (mounted) _showMessage('Could not apply long-press speed: $error');
      return;
    }
    if (!mounted) return;
    if (!_activePointers.containsKey(pointer) ||
        _videoGesture != _VideoGesture.undecided) {
      try {
        await _controller.setSpeed(previousSpeed);
      } catch (error) {
        if (mounted) _showMessage('Could not restore playback speed: $error');
      }
      _longPressSpeedPending = false;
      return;
    }
    _speedBeforeLongPress = previousSpeed;
    _longPressSpeedTriggered = true;
    _longPressSpeedPending = false;
    setState(() => _playbackSpeed = speed);
    _showGestureIndicator(_speedLabel(speed));
    _hideGestureIndicatorSoon();
  }

  Future<void> _restoreLongPressSpeed() async {
    final previousSpeed = _speedBeforeLongPress;
    _speedBeforeLongPress = null;
    if (previousSpeed == null) return;
    try {
      await _controller.setSpeed(previousSpeed);
      if (mounted) setState(() => _playbackSpeed = previousSpeed);
    } catch (error) {
      if (mounted) _showMessage('Could not restore playback speed: $error');
    }
  }

  Future<void> _finishLongPressSpeed() async {
    _longPressSpeedTimer?.cancel();
    final task = _longPressSpeedTask;
    if (_longPressSpeedPending && task != null) await task;
    if (_longPressSpeedTriggered) await _restoreLongPressSpeed();
    _longPressSpeedPending = false;
    _longPressSpeedTriggered = false;
    _longPressSpeedTask = null;
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_screenLocked) return;
    _dismissExpandedVideoName();
    _activePointers[event.pointer] = event.position;
    final size = MediaQuery.sizeOf(context);
    _gestureAreaWidth = size.width;
    _gestureAreaHeight = size.height;
    if (_activePointers.length == 1) {
      _gestureStart = event.position;
      _videoGesture = _VideoGesture.undecided;
      _gestureSeekStart = _controller.state.position;
      _gestureSeekTarget = _gestureSeekStart;
      if (_controller.state.isPlaying) {
        _longPressSpeedTimer?.cancel();
        _longPressSpeedTimer = Timer(_longPressSpeedDelay, () {
          if (!_activePointers.containsKey(event.pointer) ||
              _videoGesture != _VideoGesture.undecided) {
            return;
          }
          _longPressSpeedPending = true;
          _longPressSpeedTask = _applyLongPressSpeed(event.pointer);
        });
      }
      return;
    }
    if (_activePointers.length == 2) {
      _longPressSpeedTimer?.cancel();
      if (_longPressSpeedPending || _longPressSpeedTriggered) {
        unawaited(_finishLongPressSpeed());
      }
      final points = _activePointers.values.toList(growable: false);
      _gesturePinchDistance = (points[0] - points[1]).distance;
      _gesturePinchScale = 1;
      _videoGesture = _VideoGesture.pinch;
      _lastTapAt = null;
      _cancelHideTimers();
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_screenLocked) return;
    if (!_activePointers.containsKey(event.pointer)) return;
    _activePointers[event.pointer] = event.position;
    if (_activePointers.length > 1) {
      if (_videoGesture != _VideoGesture.pinch) return;
      final points = _activePointers.values.toList(growable: false);
      if (_gesturePinchDistance <= 0) return;
      _gesturePinchScale =
          (points[0] - points[1]).distance / _gesturePinchDistance;
      final fill = _gesturePinchScale >= 1.04;
      final fit = _gesturePinchScale <= 0.96;
      if ((fill && _aspectMode != _VideoAspectMode.fill) ||
          (fit && _aspectMode != _VideoAspectMode.fit)) {
        setState(
          () =>
              _aspectMode = fill ? _VideoAspectMode.fill : _VideoAspectMode.fit,
        );
      }
      return;
    }
    final start = _gestureStart;
    final delta = event.position - start;
    if (_videoGesture == _VideoGesture.undecided) {
      if (delta.distance < 10) return;
      _longPressSpeedTimer?.cancel();
      _videoGesture = delta.dx.abs() >= delta.dy.abs()
          ? _VideoGesture.horizontal
          : _VideoGesture.vertical;
      _lastTapAt = null;
      _cancelHideTimers();
      if (_videoGesture == _VideoGesture.horizontal) {
        _gestureSeekStart = _controller.state.position;
      } else {
        _gestureLevelBrightness = start.dx < _gestureAreaWidth / 2;
        unawaited(_initializeLevelGesture());
      }
    }

    switch (_videoGesture) {
      case _VideoGesture.horizontal:
        final seekSeconds = ref
            .read(videoPageSettingsProvider)
            .horizontalSwipeSeekSeconds;
        final deltaMilliseconds =
            (delta.dx /
                    _gestureAreaWidth *
                    seekSeconds *
                    10 *
                    Duration.millisecondsPerSecond)
                .round();
        final target = Duration(
          milliseconds: (_gestureSeekStart.inMilliseconds + deltaMilliseconds)
              .clamp(0, _controller.state.duration.inMilliseconds)
              .toInt(),
        );
        _gestureSeekTarget = target;
        final difference = target - _gestureSeekStart;
        final sign = difference.isNegative ? '-' : '+';
        _showGestureIndicator(
          '${_formatDuration(target)} [$sign${_formatDuration(difference.abs())}]',
        );
        break;
      case _VideoGesture.vertical:
        _gestureVerticalDelta = delta.dy / _gestureAreaHeight;
        final level = (_gestureLevelStart - delta.dy / _gestureAreaHeight)
            .clamp(0.0, 1.0)
            .toDouble();
        _gestureLevel = level;
        final label = _gestureLevelBrightness ? 'Brightness' : 'Volume';
        _showGestureIndicator('$label ${(level * 100).round()}%');
        unawaited(_applyLevelGesture(level));
        break;
      case _VideoGesture.undecided:
      case _VideoGesture.pinch:
      case null:
        break;
    }
  }

  Future<void> _initializeLevelGesture() async {
    _gestureVolumeBrightnessInitialized = false;
    try {
      if (_gestureLevelBrightness) {
        _gestureLevelStart = await _controller.getWindowBrightness();
      } else {
        _gestureLevelStart = await _controller.getMediaVolume();
      }
      if (!mounted || _videoGesture != _VideoGesture.vertical) return;
      _gestureLevel = (_gestureLevelStart - _gestureVerticalDelta)
          .clamp(0.0, 1.0)
          .toDouble();
      _gestureVolumeBrightnessInitialized = true;
      await _applyLevelGesture(_gestureLevel);
    } catch (error) {
      if (mounted) _showMessage('Could not read the device level: $error');
    }
  }

  Future<void> _applyLevelGesture(double level) async {
    if (!_gestureVolumeBrightnessInitialized) return;
    try {
      if (_gestureLevelBrightness) {
        await _controller.setWindowBrightness(level);
      } else {
        await _controller.setMediaVolume(level);
      }
    } catch (error) {
      if (mounted) _showMessage('Could not adjust the device level: $error');
    }
  }

  Future<void> _onPointerUp(PointerUpEvent event) async {
    if (_screenLocked) return;
    final gesture = _videoGesture;
    final position = event.position;
    final wasLongPressSpeed =
        _longPressSpeedPending || _longPressSpeedTriggered;
    _longPressSpeedTimer?.cancel();
    _activePointers.remove(event.pointer);
    if (_activePointers.isNotEmpty) return;
    _videoGesture = null;

    if (wasLongPressSpeed) {
      await _finishLongPressSpeed();
      _scheduleHideTimers();
      return;
    }

    if (gesture == _VideoGesture.undecided || gesture == null) {
      final zone = position.dx < _gestureAreaWidth / 3
          ? 0
          : position.dx >= _gestureAreaWidth * 2 / 3
          ? 2
          : 1;
      final now = DateTime.now();
      final isDoubleTap =
          _lastTapZone == zone &&
          _lastTapAt != null &&
          now.difference(_lastTapAt!) <= const Duration(milliseconds: 350);
      if (isDoubleTap) {
        _lastTapAt = null;
        if (zone == 1) {
          await _togglePlayback();
          return;
        }
        final movement = zone == 0
            ? const Duration(seconds: -10)
            : const Duration(seconds: 10);
        final target = Duration(
          milliseconds:
              (_controller.state.position.inMilliseconds +
                      movement.inMilliseconds)
                  .clamp(0, _controller.state.duration.inMilliseconds)
                  .toInt(),
        );
        try {
          await _controller.seek(target);
        } catch (error) {
          if (mounted) _showMessage('Could not seek in this video: $error');
          return;
        }
        _showGestureIndicator(zone == 0 ? '-10s' : '+10s');
        _hideGestureIndicatorSoon();
        return;
      }
      _lastTapAt = now;
      _lastTapZone = zone;
      _toggleControls();
      return;
    }
    _lastTapAt = null;
    if (gesture == _VideoGesture.horizontal) {
      final target = _gestureSeekTarget;
      if (target != null && target != _gestureSeekStart) {
        try {
          await _controller.seek(target);
        } catch (error) {
          if (mounted) _showMessage('Could not seek in this video: $error');
        }
      }
      if (target != null) {
        final difference = target - _gestureSeekStart;
        final sign = difference.isNegative ? '-' : '+';
        _showGestureIndicator(
          '${_formatDuration(target)} [$sign${_formatDuration(difference.abs())}]',
        );
      }
    }
    if (gesture == _VideoGesture.vertical) {
      _gestureVolumeBrightnessInitialized = false;
    }
    _hideGestureIndicatorSoon();
    _scheduleHideTimers();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (_screenLocked) return;
    _longPressSpeedTimer?.cancel();
    if (_longPressSpeedPending || _longPressSpeedTriggered) {
      unawaited(_finishLongPressSpeed());
    }
    _activePointers.remove(event.pointer);
    if (_activePointers.isNotEmpty) return;
    _videoGesture = null;
    _gestureVolumeBrightnessInitialized = false;
    _gestureSeekTarget = null;
    _hideGestureIndicatorSoon();
    _scheduleHideTimers();
  }

  bool _atEnd(VideoPlayerState state) =>
      state.duration > Duration.zero &&
      state.position >= state.duration - const Duration(milliseconds: 200);

  String _formatDuration(Duration duration) {
    final seconds = duration.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainder = seconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:'
          '${remainder.toString().padLeft(2, '0')}';
    }
    return '$minutes:${remainder.toString().padLeft(2, '0')}';
  }

  String _speedLabel(double speed) =>
      '${speed.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '.0')}x';

  Widget _buildVideo(VideoPlayerState state) {
    final textureId = state.textureId;
    if (!_orientationReady || textureId == null) {
      return const ColoredBox(color: Colors.black);
    }
    if (!state.hasVideoSize) {
      return SizedBox.expand(child: Texture(textureId: textureId));
    }
    final quarterTurns = (state.rotationDegrees % 360) ~/ 90;
    final video = RotatedBox(
      quarterTurns: quarterTurns,
      child: SizedBox(
        width: state.width.toDouble(),
        height: state.height.toDouble(),
        child: Texture(textureId: textureId),
      ),
    );
    return ClipRect(
      child: LayoutBuilder(
        builder: (context, constraints) => TweenAnimationBuilder<double>(
          tween: Tween<double>(
            end: _aspectMode == _VideoAspectMode.fill ? 1.04 : 1,
          ),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
          builder: (context, scale, _) {
            final scaledVideo = Transform.scale(scale: scale, child: video);
            return SizedBox.expand(
              child: switch (_aspectMode) {
                _VideoAspectMode.fit => FittedBox(
                  fit: BoxFit.contain,
                  child: video,
                ),
                _VideoAspectMode.fill => FittedBox(
                  fit: BoxFit.cover,
                  child: scaledVideo,
                ),
                _VideoAspectMode.stretch => FittedBox(
                  fit: BoxFit.fill,
                  child: video,
                ),
                _VideoAspectMode.wide => Center(
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: FittedBox(fit: BoxFit.cover, child: scaledVideo),
                  ),
                ),
                _VideoAspectMode.standard => Center(
                  child: AspectRatio(
                    aspectRatio: 4 / 3,
                    child: FittedBox(fit: BoxFit.cover, child: scaledVideo),
                  ),
                ),
                _VideoAspectMode.original => Center(child: video),
              },
            );
          },
        ),
      ),
    );
  }

  Widget _iconButton({
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    VoidCallback? onLongPress,
    double size = 26,
    double buttonSize = 48,
    bool active = false,
  }) {
    final button = IconButton.filled(
      tooltip: tooltip,
      onPressed: onPressed == null
          ? null
          : () {
              _onControlUsed();
              onPressed();
            },
      style: ButtonStyle(
        fixedSize: WidgetStatePropertyAll(Size.square(buttonSize)),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? Colors.black.withValues(alpha: 0.22)
              : active
              ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.8)
              : Colors.black.withValues(alpha: 0.46),
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.disabled)
              ? Colors.white38
              : Colors.white,
        ),
        shape: const WidgetStatePropertyAll(CircleBorder()),
      ),
      icon: Icon(icon, size: size),
    );
    if (onLongPress == null) return button;
    return GestureDetector(
      onLongPress: () {
        _onControlUsed();
        onLongPress();
      },
      child: button,
    );
  }

  String get _displayVideoName {
    final name = _currentItem.name;
    final extension = name.lastIndexOf('.');
    return extension > 0 ? name.substring(0, extension) : name;
  }

  String _middleEllipsis(String text, double width, TextStyle style) {
    bool exceedsTwoLines(String value) {
      final painter = TextPainter(
        text: TextSpan(text: value, style: style),
        maxLines: 2,
        textDirection: Directionality.of(context),
        textScaler: TextScaler.noScaling,
      )..layout(maxWidth: width);
      return painter.didExceedMaxLines;
    }

    if (!exceedsTwoLines(text)) return text;
    final suffixLength = text.length < 5 ? text.length : 5;
    final suffix = text.substring(text.length - suffixLength);
    for (
      var prefixLength = text.length - suffixLength;
      prefixLength >= 0;
      prefixLength--
    ) {
      final candidate = '${text.substring(0, prefixLength)}...$suffix';
      if (!exceedsTwoLines(candidate)) return candidate;
    }
    return '...$suffix';
  }

  bool _fitsOneLine(String text, double width, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: TextScaler.noScaling,
    )..layout(maxWidth: width);
    return !painter.didExceedMaxLines;
  }

  void _onVideoNameMarqueeComplete() {
    if (mounted) setState(() => _expandedVideoName = false);
  }

  Widget _buildVideoName() {
    final enlargedStyle = TextStyle(
      color: Colors.white,
      fontSize: 15,
      height: 1,
      fontWeight: FontWeight.w500,
    );
    final twoLineStyle = enlargedStyle.copyWith(fontSize: 14);
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (_expandedVideoName) {
            return GestureDetector(
              onTap: _dismissExpandedVideoName,
              child: MarqueeText(
                _displayVideoName,
                style: enlargedStyle,
                styleMode: MarqueeStyle.continuousLoop,
                repeatCount: 3,
                onRepeatComplete: _onVideoNameMarqueeComplete,
                isActive: _controlsVisible,
              ),
            );
          }
          final enlargedName = _middleEllipsis(
            _displayVideoName,
            constraints.maxWidth,
            enlargedStyle,
          );
          final usesTwoLines = !_fitsOneLine(
            enlargedName,
            constraints.maxWidth,
            enlargedStyle,
          );
          final style = usesTwoLines ? twoLineStyle : enlargedStyle;
          final shortenedName = _middleEllipsis(
            _displayVideoName,
            constraints.maxWidth,
            style,
          );
          final isShortened = shortenedName != _displayVideoName;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: isShortened
                ? () => setState(() => _expandedVideoName = true)
                : null,
            child: SizedBox(
              height: 44,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  shortenedName,
                  style: style,
                  maxLines: 2,
                  overflow: TextOverflow.clip,
                  textScaler: TextScaler.noScaling,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildSpeedButton(TextScaler scaler) => SizedBox(
    key: _speedButtonKey,
    width: 48,
    height: 44,
    child: TextButton(
      onPressed: () {
        _onControlUsed();
        _openSpeedMenu();
      },
      style: ButtonStyle(
        backgroundColor: WidgetStatePropertyAll(
          Colors.black.withValues(alpha: 0.46),
        ),
        foregroundColor: const WidgetStatePropertyAll(Colors.white),
        shape: const WidgetStatePropertyAll(CircleBorder()),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          _speedLabel(_playbackSpeed),
          style: TextStyle(
            fontSize: scaler.scale(12),
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    ),
  );

  Widget _buildTopControls(
    VideoPlayerState state,
    TextScaler scaler,
  ) => SafeArea(
    bottom: false,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _iconButton(
                tooltip: 'Back',
                icon: Icons.arrow_back,
                buttonSize: 40,
                size: 23,
                onPressed: _handlePlayerBackPressed,
              ),
              const SizedBox(width: 4),
              Expanded(child: _buildVideoName()),
              _iconButton(
                tooltip: state.subtitleTracks.isEmpty
                    ? 'No captions available'
                    : state.selectedSubtitleTrackId == null
                    ? 'Turn captions on'
                    : 'Turn captions off',
                icon: state.selectedSubtitleTrackId == null
                    ? Icons.closed_caption_outlined
                    : Icons.closed_caption,
                buttonSize: 38,
                size: 21,
                onPressed: state.subtitleTracks.isEmpty
                    ? null
                    : _toggleSubtitles,
                onLongPress: state.subtitleTracks.length < 2
                    ? null
                    : _chooseSubtitleTrack,
              ),
              _iconButton(
                tooltip: _backgroundAudioEnabled
                    ? 'Turn background audio off'
                    : 'Allow background audio',
                icon: Icons.headphones,
                buttonSize: 38,
                size: 21,
                active: _backgroundAudioEnabled,
                onPressed: _toggleBackgroundAudio,
              ),
              _iconButton(
                tooltip: 'Playlist',
                icon: Icons.queue_music,
                buttonSize: 38,
                size: 21,
                active: _playlistPanelOpen,
                onPressed: _togglePlaylistPanel,
              ),
              SizedBox(
                key: _optionsButtonKey,
                child: _iconButton(
                  tooltip: 'More options',
                  icon: Icons.more_vert,
                  buttonSize: 38,
                  size: 21,
                  onPressed: _openOptionsMenu,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _iconButton(
                  tooltip: 'Toggle orientation',
                  icon: Icons.screen_rotation_alt,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _toggleOrientation,
                ),
                _buildSpeedButton(scaler),
                _iconButton(
                  tooltip: 'Aspect ratio: ${_aspectMode.label}',
                  icon: Icons.aspect_ratio,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _cycleAspectMode,
                ),
                SizedBox(
                  key: _sleepTimerButtonKey,
                  child: _iconButton(
                    tooltip: 'Sleep timer: $_sleepTimerDescription',
                    icon: Icons.timer_outlined,
                    buttonSize: 40,
                    size: 21,
                    onPressed: _openSleepTimerMenu,
                  ),
                ),
                _iconButton(
                  tooltip: _isMuted ? 'Unmute' : 'Mute',
                  icon: _isMuted ? Icons.volume_off : Icons.volume_up,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _toggleMute,
                ),
                _iconButton(
                  tooltip: _nightMode ? 'Turn Night mode off' : 'Night mode',
                  icon: _nightMode ? Icons.dark_mode : Icons.dark_mode_outlined,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _toggleNightMode,
                ),
                _iconButton(
                  tooltip: _moreControlsExpanded
                      ? 'Hide more controls'
                      : 'More controls',
                  icon: _moreControlsExpanded
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                  buttonSize: 36,
                  size: 21,
                  onPressed: _toggleMoreControls,
                ),
              ],
            ),
          ),
          if (_moreControlsExpanded)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _iconButton(
                    tooltip: _shuffleEnabled ? 'Shuffle on' : 'Shuffle off',
                    icon: Icons.shuffle,
                    buttonSize: 40,
                    size: 21,
                    onPressed: _toggleShuffle,
                  ),
                  _iconButton(
                    tooltip: 'Repeat ${_repeatMode.label}',
                    icon: switch (_repeatMode) {
                      _RepeatMode.off => Icons.repeat,
                      _RepeatMode.all => Icons.repeat,
                      _RepeatMode.one => Icons.repeat_one,
                    },
                    buttonSize: 40,
                    size: 21,
                    onPressed: _cycleRepeatMode,
                  ),
                  _iconButton(
                    tooltip: _abPointA == null
                        ? 'Set A-B loop point A'
                        : _abPointB == null
                        ? 'Set A-B loop point B'
                        : 'Clear A-B loop',
                    icon: Icons.loop,
                    buttonSize: 40,
                    size: 21,
                    onPressed: _cycleAbLoop,
                  ),
                ],
              ),
            ),
        ],
      ),
    ),
  );

  final GlobalKey _speedButtonKey = GlobalKey();

  Widget _buildBottomControls(
    VideoPlayerState state,
    TextScaler scaler,
    VideoScrubberColor scrubberColor,
  ) {
    final duration = state.duration;
    final totalMilliseconds = duration.inMilliseconds
        .toDouble()
        .clamp(1, double.infinity)
        .toDouble();
    final position = _seekDragging
        ? _seekTarget ?? _displayPosition
        : _displayPosition;
    final positionMilliseconds = position.inMilliseconds
        .toDouble()
        .clamp(0, totalMilliseconds)
        .toDouble();
    final textStyle = TextStyle(
      color: Colors.white,
      fontSize: scaler.scale(14),
    );
    final isAtEnd = state.isEnded || _atEnd(state);
    final centerIcon = state.isPlaying
        ? Icons.pause
        : isAtEnd
        ? Icons.replay
        : Icons.play_arrow;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_seekDragging && _seekTarget != null)
              Text(_formatDuration(_seekTarget!), style: textStyle),
            Row(
              children: [
                Text(_formatDuration(position), style: textStyle),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 7.5,
                      ),
                    ),
                    child: Slider(
                      value: positionMilliseconds,
                      min: 0,
                      max: totalMilliseconds,
                      onChangeStart: _beginSeek,
                      onChanged: _updateSeek,
                      onChangeEnd: _commitSeek,
                      activeColor: switch (scrubberColor) {
                        VideoScrubberColor.blue => Colors.blueAccent,
                        VideoScrubberColor.red => Colors.redAccent,
                      },
                      inactiveColor: Colors.white38,
                    ),
                  ),
                ),
                Text(_formatDuration(duration), style: textStyle),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                _iconButton(
                  tooltip: 'Lock screen',
                  icon: Icons.lock_outline,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _toggleScreenLock,
                ),
                _iconButton(
                  tooltip: 'Back 10 seconds',
                  icon: Icons.replay_10,
                  buttonSize: 40,
                  size: 25,
                  onPressed: () => _seekBy(const Duration(seconds: -10)),
                ),
                _iconButton(
                  tooltip: 'Go to start',
                  icon: Icons.first_page,
                  buttonSize: 40,
                  size: 23,
                  onPressed: _jumpToStart,
                ),
                _iconButton(
                  tooltip: state.isPlaying ? 'Pause' : 'Play',
                  icon: centerIcon,
                  onPressed: _togglePlayback,
                  buttonSize: 44,
                  size: 28,
                ),
                _iconButton(
                  tooltip: 'Go to end',
                  icon: Icons.last_page,
                  buttonSize: 40,
                  size: 23,
                  onPressed: _jumpToEnd,
                ),
                _iconButton(
                  tooltip: 'Forward 10 seconds',
                  icon: Icons.forward_10,
                  buttonSize: 40,
                  size: 25,
                  onPressed: () => _seekBy(const Duration(seconds: 10)),
                ),
                _iconButton(
                  tooltip: _aspectMode == _VideoAspectMode.fit
                      ? 'Fill screen'
                      : 'Fit video',
                  icon: _aspectMode == _VideoAspectMode.fit
                      ? Icons.crop
                      : Icons.fit_screen,
                  buttonSize: 40,
                  size: 21,
                  onPressed: _toggleFitFill,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGestureIndicator(
    String message,
    TextScaler scaler, {
    required bool progressBarVisible,
  }) {
    final isPortrait =
        MediaQuery.orientationOf(context) == Orientation.portrait;
    final bottom =
        MediaQuery.paddingOf(context).bottom +
        _playerBottomControlsPadding +
        _playerBottomActionRowHeight;
    final indicator = IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.62),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Text(
            message,
            style: TextStyle(
              color: Colors.white,
              fontSize: scaler.scale(18),
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );

    if (!isPortrait && !progressBarVisible) {
      return Positioned(
        left: 0,
        right: 0,
        bottom: bottom + _playerProgressRowHeight / 2,
        child: FractionalTranslation(
          translation: const Offset(0, -0.5),
          child: Center(child: indicator),
        ),
      );
    }

    return Positioned(
      left: 0,
      right: 0,
      bottom: bottom + _playerProgressRowHeight + _gestureIndicatorGap,
      child: Center(child: indicator),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(
      videoPlayerControllerProvider(widget.sessionId),
    );
    final state = controller.state;
    final error = state.error;
    final scaler = MediaQuery.textScalerOf(context);
    final videoSettings = ref.watch(videoPageSettingsProvider);
    final scrubberColor = videoSettings.scrubberColor;
    final library = _playlistPanelOpen ? widget.videoLibrary : null;
    final chooserAppSettings = _playlistChooserOpen
        ? ref.watch(appSettingsProvider)
        : null;
    final gestureIndicator = _gestureIndicator;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) => _onPopInvoked(didPop),
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Listener(
          onPointerDown: (_) {
            _notePlayerTouch();
            if (_expandedVideoName && !_screenLocked) {
              _dismissExpandedVideoName();
            }
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(
                color: Colors.black,
                child: error == null
                    ? Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: _onPointerDown,
                        onPointerMove: _onPointerMove,
                        onPointerUp: _onPointerUp,
                        onPointerCancel: _onPointerCancel,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            _buildVideo(state),
                            if (_nightMode)
                              const Positioned.fill(
                                child: IgnorePointer(
                                  child: ColoredBox(color: Color(0x24FFB74D)),
                                ),
                              ),
                          ],
                        ),
                      )
                    : Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'This device cannot play this video',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: scaler.scale(16),
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 12),
                              FilledButton(
                                onPressed: _openWithAnotherApp,
                                child: Text(
                                  'Open with another app',
                                  style: TextStyle(fontSize: scaler.scale(14)),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
              ),
              if (error == null && !state.isReady)
                const Center(
                  child: CircularProgressIndicator(color: Colors.white),
                ),
              if (error == null &&
                  state.isReady &&
                  !state.isPlaying &&
                  !state.isEnded &&
                  !_controlsVisible &&
                  !_screenLocked)
                Center(
                  child: IconButton.filled(
                    tooltip: 'Play',
                    onPressed: _togglePlayback,
                    icon: const Icon(Icons.play_arrow, size: 48),
                    style: ButtonStyle(
                      fixedSize: WidgetStatePropertyAll(Size(88, 88)),
                      backgroundColor: WidgetStatePropertyAll(
                        Color(0x99000000),
                      ),
                      foregroundColor: WidgetStatePropertyAll(Colors.white),
                    ),
                  ),
                ),
              if (gestureIndicator != null)
                _buildGestureIndicator(
                  gestureIndicator,
                  scaler,
                  progressBarVisible: _controlsVisible && error == null,
                ),
              if (_controlsVisible)
                Positioned.fill(
                  child: Column(
                    children: [
                      DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0xB8000000), Colors.transparent],
                          ),
                        ),
                        child: SizedBox(
                          width: double.infinity,
                          child: _buildTopControls(state, scaler),
                        ),
                      ),
                      const Spacer(),
                      if (error == null)
                        DecoratedBox(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [Color(0xD9000000), Colors.transparent],
                            ),
                          ),
                          child: SizedBox(
                            width: double.infinity,
                            child: _buildBottomControls(
                              state,
                              scaler,
                              scrubberColor,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              if (error == null &&
                  state.subtitleCueText?.isNotEmpty == true &&
                  state.selectedSubtitleTrackId != null)
                Positioned(
                  left: 24,
                  right: 24,
                  bottom:
                      MediaQuery.viewPaddingOf(context).bottom +
                      (_controlsVisible ? 116 : 28),
                  child: IgnorePointer(
                    child: Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: Text(
                            state.subtitleCueText!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: scaler.scale(18),
                              fontWeight: FontWeight.w600,
                              shadows: const [
                                Shadow(color: Colors.black, blurRadius: 4),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_controlsVisible && !_screenLocked) ...[
                Positioned(
                  left: MediaQuery.viewPaddingOf(context).left + 8,
                  top: MediaQuery.sizeOf(context).height / 2 - 24,
                  child: _iconButton(
                    tooltip: 'Previous video',
                    icon: Icons.chevron_left,
                    buttonSize: 44,
                    size: 32,
                    onPressed: _queueTarget(-1) != null ? playPrevious : null,
                  ),
                ),
                Positioned(
                  right: MediaQuery.viewPaddingOf(context).right + 8,
                  top: MediaQuery.sizeOf(context).height / 2 - 24,
                  child: _iconButton(
                    tooltip: 'Next video',
                    icon: Icons.chevron_right,
                    buttonSize: 44,
                    size: 32,
                    onPressed: _queueTarget(1) != null ? playNext : null,
                  ),
                ),
              ],
              if (_resumeMessage case final message?)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: MediaQuery.viewPaddingOf(context).bottom + 24,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final maxWidth = (constraints.maxWidth - 32)
                          .clamp(0.0, double.infinity)
                          .toDouble();
                      final halfWidth = constraints.maxWidth * 0.5;
                      final width = maxWidth < 300
                          ? maxWidth
                          : halfWidth < 300
                          ? 300.0
                          : halfWidth;
                      return Center(
                        child: SizedBox(
                          width: width,
                          child: _buildResumeMessage(message, scaler),
                        ),
                      );
                    },
                  ),
                ),
              if (_playlistPanelOpen)
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final widthFactor =
                          MediaQuery.orientationOf(context) ==
                              Orientation.portrait
                          ? _playlistPortraitWidthFactor
                          : _playlistLandscapeWidthFactor;
                      final panelItems = _playlistPanelItems();
                      return Stack(
                        children: [
                          Positioned.fill(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: _closePlaylistPanel,
                              child: ColoredBox(
                                color: Theme.of(
                                  context,
                                ).colorScheme.scrim.withValues(alpha: 0.18),
                              ),
                            ),
                          ),
                          Align(
                            alignment: Alignment.centerRight,
                            child: SizedBox(
                              width: constraints.maxWidth * widthFactor,
                              height: constraints.maxHeight,
                              child: VideoPlaylistPanel(
                                items: panelItems,
                                currentPath: _currentItem.path,
                                isChoosing: _playlistChooserOpen,
                                chooser: _buildPlaylistChooser(
                                  library,
                                  videoSettings,
                                  chooserAppSettings,
                                ),
                                onAdd: _openPlaylistChooser,
                                onSave: () =>
                                    unawaited(_savePlaylistFromPanel()),
                                onTapItem: (item) {
                                  final index = _items.indexWhere(
                                    (candidate) => candidate.path == item.path,
                                  );
                                  if (index >= 0) unawaited(_playAt(index));
                                },
                                onRemoveItem: (item) =>
                                    unawaited(_removePlaylistItem(item)),
                                onReorder: _reorderPlaylist,
                                onClosePlaylist: _closePlaylist,
                                onBackToPlaylist: () => setState(
                                  () => _playlistChooserOpen = false,
                                ),
                                onCancelChooser: () => setState(
                                  () => _playlistChooserOpen = false,
                                ),
                                onDoneChooser: _applyChooserSelection,
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              if (_screenLocked)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _showUnlockHint,
                    child: const SizedBox.expand(),
                  ),
                ),
              if (_screenLocked && _unlockHintVisible)
                Positioned(
                  top: MediaQuery.viewPaddingOf(context).top + 8,
                  right: MediaQuery.viewPaddingOf(context).right + 8,
                  child: Tooltip(
                    message: 'Long press to unlock',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onLongPress: _unlockScreen,
                      child: SizedBox(
                        width: 72,
                        height: 72,
                        child: Center(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.72),
                              shape: BoxShape.circle,
                            ),
                            child: const Padding(
                              padding: EdgeInsets.all(14),
                              child: Icon(
                                Icons.lock_open,
                                size: 28,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (_orientationTransitioning)
                const Positioned.fill(child: ColoredBox(color: Colors.black)),
            ],
          ),
        ),
      ),
    );
  }
}

enum _RepeatMode {
  off('Off'),
  all('All'),
  one('One');

  const _RepeatMode(this.label);

  final String label;
}

enum _SleepTimerMode { off, afterDuration, currentVideoEnd, afterInactivity }

enum _VideoGesture { undecided, horizontal, vertical, pinch }

enum _VideoAspectMode {
  fit('Fit'),
  fill('Fill'),
  stretch('Stretch'),
  wide('16:9'),
  standard('4:3'),
  original('Original size');

  const _VideoAspectMode(this.label);

  final String label;
}

class _ResumeStartupDialog extends StatelessWidget {
  const _ResumeStartupDialog({required this.videoName, required this.position});

  final String videoName;
  final String position;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: const Text('Resume video?'),
      content: Text('Continue $videoName from $position?'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Start from beginning'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Resume'),
        ),
      ],
    ),
  );
}
