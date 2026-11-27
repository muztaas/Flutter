import 'dart:typed_data';

import '../entities/audio_playback_state.dart';
import '../entities/audio_playlist.dart';
import '../entities/audio_repeat_mode.dart';
import '../entities/audio_track.dart';
import '../entities/audio_track_label.dart';
import '../entities/sort_rule.dart';

abstract class AudioPlayerRepository {
  Stream<AudioPlaybackState> get states;

  Stream<Map<String, AudioTrackLabel>> get audioLabelChanges;

  Future<AudioPlaybackState?> getPlaybackState();

  Future<Uint8List?> getArtwork(String path);

  Future<int?> getTrackDuration(String path);

  Future<List<AudioTrack>> tracksInLibrary(
    String rootPath, {
    required Set<String> extensions,
  });

  Future<List<AudioTrack>> tracksForPaths(List<String> paths);

  Future<void> synchronizeAudioLibrary(List<AudioTrack> tracks);

  Future<List<String>> recentlyPlayedPaths();

  Future<void> recordRecentlyPlayed(
    String path, {
    String? previousPath,
    bool previousCompleted = false,
  });

  Future<void> markAudioPlaybackCompleted(String path);

  Future<void> clearRecentlyPlayed();

  Future<Map<String, AudioTrackLabel>> audioTrackLabels();

  Future<void> setAudioTrackLabel(List<String> paths, AudioTrackLabel label);

  Future<void> moveAudioPathReferences(String oldPath, String newPath);

  Future<void> removeAudioPathReferences(
    String path, {
    required bool recursive,
  });

  Future<List<AudioPlaylist>> listPlaylists();

  Future<void> savePlaylist(AudioPlaylist playlist);

  Future<void> deletePlaylist(String id);

  Future<List<AudioTrack>> tracksInFolder(
    String path, {
    required Set<String> extensions,
    List<String>? orderedPaths,
    SortField sortField = SortField.name,
    SortOrder sortOrder = SortOrder.ascending,
  });

  Future<void> play(
    List<AudioTrack> tracks,
    int currentIndex, {
    required String mode,
    bool preservePlayback = false,
  });

  Future<void> togglePlayback();

  Future<void> seekTo(int positionMilliseconds);

  Future<void> setRepeatMode(AudioRepeatMode mode);

  Future<void> setPlaybackSpeed(double speed);

  Future<void> setVolume(double volume);

  Future<double> getMediaVolume();

  Future<void> setMediaVolume(double volume);

  Future<void> skipPrevious();

  Future<void> skipNext();

  Future<void> renameQueuedTrack(AudioTrack track);

  Future<void> removeQueuedTrack(String path);

  Future<void> stop();
}

abstract interface class AudioLibrarySnapshotRepository {
  Future<List<AudioTrack>?> loadAudioTracksSnapshot({
    required String driveId,
    required String drivePath,
  });

  Future<void> saveAudioTracksSnapshot({
    required String driveId,
    required String drivePath,
    required List<AudioTrack> tracks,
  });
}
