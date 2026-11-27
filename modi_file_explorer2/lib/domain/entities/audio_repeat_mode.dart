enum AudioRepeatMode {
  off,
  one,
  all;

  AudioRepeatMode get next => switch (this) {
    AudioRepeatMode.off => AudioRepeatMode.all,
    AudioRepeatMode.all => AudioRepeatMode.one,
    AudioRepeatMode.one => AudioRepeatMode.off,
  };

  String get label => switch (this) {
    AudioRepeatMode.off => 'Repeat off',
    AudioRepeatMode.one => 'Repeat one',
    AudioRepeatMode.all => 'Repeat all',
  };

  int get platformValue => switch (this) {
    AudioRepeatMode.off => 0,
    AudioRepeatMode.one => 1,
    AudioRepeatMode.all => 2,
  };

  static AudioRepeatMode fromPlatformValue(int value) => switch (value) {
    1 => AudioRepeatMode.one,
    2 => AudioRepeatMode.all,
    _ => AudioRepeatMode.off,
  };
}
