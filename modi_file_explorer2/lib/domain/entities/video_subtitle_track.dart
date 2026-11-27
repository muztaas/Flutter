class VideoSubtitleTrack {
  const VideoSubtitleTrack({
    required this.id,
    required this.label,
    this.language,
    this.isSelected = false,
  });

  final String id;
  final String label;
  final String? language;
  final bool isSelected;
}
