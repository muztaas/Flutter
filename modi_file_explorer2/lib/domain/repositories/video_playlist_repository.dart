import '../entities/video_playlist.dart';

abstract class VideoPlaylistRepository {
  Future<List<VideoPlaylist>> list();

  Future<VideoPlaylist> create({
    required String name,
    required List<VideoPlaylistEntry> videos,
    bool isTemporary = false,
    String? currentDriveId,
    String? currentRelativePath,
    int positionMilliseconds = 0,
  });

  Future<void> save(VideoPlaylist playlist);

  Future<VideoPlaylist> rename(String id, String name);

  Future<void> remove(String id);

  Future<void> updateVideoPath({
    required String driveId,
    required String oldRelativePath,
    String? newRelativePath,
    String? newDriveId,
  });
}
