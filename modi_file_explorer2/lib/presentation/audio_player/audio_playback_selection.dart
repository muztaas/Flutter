import 'dart:io';

import '../../domain/entities/audio_play_mode.dart';
import '../../domain/entities/audio_repeat_mode.dart';
import '../../domain/entities/audio_playback_state.dart';
import '../../domain/entities/audio_track.dart';
import '../../domain/repositories/audio_player_repository.dart';

bool shouldRestoreAudioPlayback({
  required AudioPlaybackState? playback,
  required String requestedPath,
}) =>
    playback != null &&
    playback.queueLength > 0 &&
    playback.path == requestedPath;

List<AudioTrack> initialAudioQueueForSelection({
  required String path,
  required AudioPlayMode mode,
  List<String>? queuePaths,
}) {
  final paths = mode == AudioPlayMode.singleTrack
      ? [path]
      : queuePaths == null || queuePaths.isEmpty
      ? [path]
      : [...queuePaths];
  if (!paths.contains(path)) paths.add(path);
  return paths
      .map(
        (trackPath) => AudioTrack(
          path: trackPath,
          title:
              trackPath
                  .split(RegExp(r'[/\\]'))
                  .where((part) => part.isNotEmpty)
                  .lastOrNull ??
              trackPath,
          folder: File(trackPath).parent.path,
        ),
      )
      .toList(growable: false);
}

Future<void> playAudioSelection({
  required AudioPlayerRepository repository,
  required List<AudioTrack> queue,
  required String path,
  required AudioPlayMode mode,
  required bool preservePlayback,
}) async {
  final index = queue.indexWhere((track) => track.path == path);
  if (index < 0) {
    throw ArgumentError.value(path, 'path', 'The selected audio is not queued');
  }
  if (mode == AudioPlayMode.singleTrack) {
    await repository.setRepeatMode(AudioRepeatMode.off);
  }
  await repository.play(
    queue,
    index,
    mode: mode.name,
    preservePlayback: preservePlayback,
  );
}
