import 'audio_repeat_mode.dart';

class AudioPlaybackState {
  const AudioPlaybackState({
    this.isPlaying = false,
    this.isLoading = false,
    this.path,
    this.title,
    this.folder,
    this.positionMilliseconds = 0,
    this.durationMilliseconds = 0,
    this.queueIndex = 0,
    this.queueLength = 0,
    this.mode = 'folder',
    this.error,
    this.isStopped = false,
    this.notificationTapped = false,
    this.isPlaybackCompleted = false,
    this.completedPath,
    this.queuePaths = const [],
    this.repeatMode = 0,
    this.playbackSpeed = 1,
    this.volume = 1,
  });

  final bool isPlaying;
  final bool isLoading;
  final String? path;
  final String? title;
  final String? folder;
  final int positionMilliseconds;
  final int durationMilliseconds;
  final int queueIndex;
  final int queueLength;
  final String mode;
  final String? error;
  final bool isStopped;
  final bool notificationTapped;
  final bool isPlaybackCompleted;
  final String? completedPath;
  final List<String> queuePaths;
  final int repeatMode;
  final double playbackSpeed;
  final double volume;

  AudioRepeatMode get repeat => AudioRepeatMode.fromPlatformValue(repeatMode);
}

class AudioPlaybackStatusTransition {
  const AudioPlaybackStatusTransition({
    required this.completedPath,
    required this.shouldMarkCompleted,
    required this.shouldRecordCurrentPath,
    required this.previousPath,
    required this.previousCompleted,
  });

  final String? completedPath;
  final bool shouldMarkCompleted;
  final bool shouldRecordCurrentPath;
  final String? previousPath;
  final bool previousCompleted;
}

AudioPlaybackStatusTransition resolveAudioPlaybackStatusTransition({
  required AudioPlaybackState state,
  required String? lastRecordedPath,
  required String? lastCompletedPath,
}) {
  final completedPath =
      state.completedPath ?? (state.isPlaybackCompleted ? state.path : null);
  final currentPathChanged =
      state.path != null && state.path != lastRecordedPath;

  return AudioPlaybackStatusTransition(
    completedPath: completedPath,
    shouldMarkCompleted:
        completedPath != null && completedPath != lastCompletedPath,
    shouldRecordCurrentPath: currentPathChanged,
    previousPath: currentPathChanged ? lastRecordedPath : null,
    previousCompleted:
        lastRecordedPath != null &&
        (lastCompletedPath == lastRecordedPath ||
            completedPath == lastRecordedPath),
  );
}

bool shouldExitAudioPlayerAfterPlayback({
  required AudioPlaybackState state,
  required bool exitAfterPlayback,
  required bool repeatOverridesAutoExit,
}) {
  if (!exitAfterPlayback) return false;
  final repeatMode = state.repeat;
  if (repeatMode != AudioRepeatMode.off) {
    if (repeatOverridesAutoExit) return false;
    if (repeatMode == AudioRepeatMode.one) {
      return state.completedPath != null || state.isPlaybackCompleted;
    }
    return state.completedPath != null &&
        state.queueLength > 0 &&
        state.queueIndex == 0;
  }
  return state.isPlaybackCompleted;
}
