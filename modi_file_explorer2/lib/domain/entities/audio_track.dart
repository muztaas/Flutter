class AudioTrack {
  const AudioTrack({
    required this.path,
    required this.title,
    required this.folder,
    this.size = 0,
    this.modifiedMilliseconds = 0,
    this.isHidden = false,
    this.isInsideNomedia = false,
  });

  final String path;
  final String title;
  final String folder;
  final int size;
  final int modifiedMilliseconds;
  final bool isHidden;
  final bool isInsideNomedia;

  AudioTrack copyWith({
    String? path,
    String? title,
    String? folder,
    int? size,
    int? modifiedMilliseconds,
    bool? isHidden,
    bool? isInsideNomedia,
  }) => AudioTrack(
    path: path ?? this.path,
    title: title ?? this.title,
    folder: folder ?? this.folder,
    size: size ?? this.size,
    modifiedMilliseconds: modifiedMilliseconds ?? this.modifiedMilliseconds,
    isHidden: isHidden ?? this.isHidden,
    isInsideNomedia: isInsideNomedia ?? this.isInsideNomedia,
  );
}
