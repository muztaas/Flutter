import 'video_subtitle_track.dart';

class VideoPlayerState {
  const VideoPlayerState({
    this.textureId,
    this.isReady = false,
    this.isPlaying = false,
    this.isEnded = false,
    this.currentPath,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.width = 0,
    this.height = 0,
    this.rotationDegrees = 0,
    this.resumedPosition = Duration.zero,
    this.subtitleTracks = const [],
    this.selectedSubtitleTrackId,
    this.subtitleCueText,
    this.error,
  });

  final int? textureId;
  final bool isReady;
  final bool isPlaying;
  final bool isEnded;
  final String? currentPath;
  final Duration position;
  final Duration duration;
  final int width;
  final int height;
  final int rotationDegrees;
  final Duration resumedPosition;
  final List<VideoSubtitleTrack> subtitleTracks;
  final String? selectedSubtitleTrackId;
  final String? subtitleCueText;
  final String? error;

  bool get hasVideoSize => width > 0 && height > 0;

  VideoPlayerState copyWith({
    int? textureId,
    bool? isReady,
    bool? isPlaying,
    bool? isEnded,
    String? currentPath,
    Duration? position,
    Duration? duration,
    int? width,
    int? height,
    int? rotationDegrees,
    Duration? resumedPosition,
    List<VideoSubtitleTrack>? subtitleTracks,
    String? selectedSubtitleTrackId,
    bool clearSelectedSubtitleTrack = false,
    String? subtitleCueText,
    bool clearSubtitleCueText = false,
    String? error,
    bool clearError = false,
  }) => VideoPlayerState(
    textureId: textureId ?? this.textureId,
    isReady: isReady ?? this.isReady,
    isPlaying: isPlaying ?? this.isPlaying,
    isEnded: isEnded ?? this.isEnded,
    currentPath: currentPath ?? this.currentPath,
    position: position ?? this.position,
    duration: duration ?? this.duration,
    width: width ?? this.width,
    height: height ?? this.height,
    rotationDegrees: rotationDegrees ?? this.rotationDegrees,
    resumedPosition: resumedPosition ?? this.resumedPosition,
    subtitleTracks: subtitleTracks ?? this.subtitleTracks,
    selectedSubtitleTrackId: clearSelectedSubtitleTrack
        ? null
        : selectedSubtitleTrackId ?? this.selectedSubtitleTrackId,
    subtitleCueText: clearSubtitleCueText
        ? null
        : subtitleCueText ?? this.subtitleCueText,
    error: clearError ? null : error ?? this.error,
  );
}
