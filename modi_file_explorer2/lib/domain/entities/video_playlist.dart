class VideoPlaylistEntry {
  const VideoPlaylistEntry({required this.driveId, required this.relativePath});

  final String driveId;
  final String relativePath;

  String get key => '$driveId:$relativePath';

  Map<String, Object?> toJson() => {
    'driveId': driveId,
    'relativePath': relativePath,
  };

  factory VideoPlaylistEntry.fromJson(Map<String, Object?> json) =>
      VideoPlaylistEntry(
        driveId: json['driveId']! as String,
        relativePath: json['relativePath']! as String,
      );
}

class VideoPlaylist {
  const VideoPlaylist({
    required this.id,
    required this.name,
    required this.videos,
    this.isTemporary = false,
    this.currentDriveId,
    this.currentRelativePath,
    this.positionMilliseconds = 0,
  });

  final String id;
  final String name;
  final List<VideoPlaylistEntry> videos;
  final bool isTemporary;
  final String? currentDriveId;
  final String? currentRelativePath;
  final int positionMilliseconds;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'videos': videos.map((video) => video.toJson()).toList(),
    'isTemporary': isTemporary,
    'currentDriveId': currentDriveId,
    'currentRelativePath': currentRelativePath,
    'positionMilliseconds': positionMilliseconds,
  };

  factory VideoPlaylist.fromJson(Map<String, Object?> json) {
    final rawVideos = json['videos'];
    if (rawVideos is! List) {
      throw const FormatException('A saved video playlist has invalid videos.');
    }
    return VideoPlaylist(
      id: json['id']! as String,
      name: json['name']! as String,
      videos: rawVideos
          .map(
            (video) => VideoPlaylistEntry.fromJson(
              Map<String, Object?>.from(video as Map),
            ),
          )
          .toList(growable: false),
      isTemporary: json['isTemporary'] as bool? ?? false,
      currentDriveId: json['currentDriveId'] as String?,
      currentRelativePath: json['currentRelativePath'] as String?,
      positionMilliseconds: json['positionMilliseconds'] as int? ?? 0,
    );
  }

  VideoPlaylist copyWith({
    String? name,
    List<VideoPlaylistEntry>? videos,
    bool? isTemporary,
    String? currentDriveId,
    String? currentRelativePath,
    int? positionMilliseconds,
    bool clearCurrentVideo = false,
  }) => VideoPlaylist(
    id: id,
    name: name ?? this.name,
    videos: videos ?? this.videos,
    isTemporary: isTemporary ?? this.isTemporary,
    currentDriveId: clearCurrentVideo
        ? null
        : currentDriveId ?? this.currentDriveId,
    currentRelativePath: clearCurrentVideo
        ? null
        : currentRelativePath ?? this.currentRelativePath,
    positionMilliseconds: positionMilliseconds ?? this.positionMilliseconds,
  );
}
