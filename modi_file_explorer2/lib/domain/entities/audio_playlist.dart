class AudioPlaylist {
  const AudioPlaylist({
    required this.id,
    required this.name,
    required this.trackPaths,
  });

  final String id;
  final String name;
  final List<String> trackPaths;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'trackPaths': trackPaths,
  };

  factory AudioPlaylist.fromJson(Map<dynamic, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final trackPaths = json['trackPaths'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.trim().isEmpty ||
        trackPaths is! List ||
        trackPaths.any((path) => path is! String || path.isEmpty)) {
      throw const FormatException('A saved audio playlist is invalid.');
    }
    return AudioPlaylist(
      id: id,
      name: name,
      trackPaths: trackPaths.cast<String>(),
    );
  }
}
