import 'package:flutter/material.dart';

import '../../domain/entities/audio_track_label.dart';

Color audioLabelColorForLabel({
  required AudioTrackLabel label,
  required ThemeData theme,
}) => switch (label) {
  AudioTrackLabel.none => theme.colorScheme.onSurface,
  AudioTrackLabel.lastPlayed => theme.colorScheme.error,
  AudioTrackLabel.newAudio => theme.colorScheme.primary,
  AudioTrackLabel.inProgress =>
    theme.brightness == Brightness.dark
        ? Colors.lightBlue.shade400
        : Colors.lightBlue.shade700,
  AudioTrackLabel.finished =>
    theme.brightness == Brightness.dark
        ? Colors.grey.shade700
        : Colors.grey.shade600,
};
