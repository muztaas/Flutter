enum AudioTrackLabel {
  none,
  lastPlayed,
  newAudio,
  inProgress,
  finished;

  String get title => switch (this) {
    AudioTrackLabel.none => 'None',
    AudioTrackLabel.lastPlayed => 'Last Played',
    AudioTrackLabel.newAudio => 'NEW',
    AudioTrackLabel.inProgress => 'In Progress',
    AudioTrackLabel.finished => 'Finished',
  };
}
