import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../domain/entities/audio_playback_state.dart';
import '../../../domain/entities/audio_playlist.dart';
import '../../../domain/entities/audio_repeat_mode.dart';
import '../../../domain/entities/audio_track.dart';
import '../../../domain/entities/audio_track_label.dart';
import '../../../domain/entities/sort_rule.dart';
import '../../../domain/repositories/audio_player_repository.dart';
import '../../../domain/utils/shared_storage_scan_scope.dart';
import '../../../core/utils/file_name_comparator.dart';

class AndroidAudioPlayerRepository
    implements AudioPlayerRepository, AudioLibrarySnapshotRepository {
  AndroidAudioPlayerRepository() {
    _subscription = _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: _onStreamError,
    );
  }

  static const _methods = MethodChannel('modi_file_explorer2/audio_player');
  static const _events = EventChannel(
    'modi_file_explorer2/audio_player/events',
  );

  final StreamController<AudioPlaybackState> _states =
      StreamController<AudioPlaybackState>.broadcast();
  final StreamController<Map<String, AudioTrackLabel>> _audioLabelChanges =
      StreamController<Map<String, AudioTrackLabel>>.broadcast();
  late final StreamSubscription<Object?> _subscription;
  final Map<String, int?> _durationCache = {};
  final Map<String, Future<int?>> _durationRequests = {};

  @override
  Stream<AudioPlaybackState> get states => _states.stream;

  @override
  Stream<Map<String, AudioTrackLabel>> get audioLabelChanges =>
      _audioLabelChanges.stream;

  @override
  Future<AudioPlaybackState?> getPlaybackState() async {
    final payload = await _methods.invokeMapMethod<String, Object?>(
      'getPlaybackState',
    );
    return payload == null
        ? null
        : _parseState(Map<Object?, Object?>.from(payload));
  }

  @override
  Future<Uint8List?> getArtwork(String path) =>
      _methods.invokeMethod<Uint8List>('getArtwork', path);

  @override
  Future<int?> getTrackDuration(String path) {
    if (_durationCache.containsKey(path)) {
      return Future.value(_durationCache[path]);
    }
    return _durationRequests.putIfAbsent(path, () async {
      try {
        final duration = await _methods.invokeMethod<int>('getDuration', path);
        _durationCache[path] = duration;
        return duration;
      } finally {
        _durationRequests.remove(path);
      }
    });
  }

  @override
  Future<List<AudioTrack>> tracksInLibrary(
    String rootPath, {
    required Set<String> extensions,
  }) async {
    final tracks = <AudioTrack>[];
    final root = Directory(rootPath);
    if (!await root.exists()) return tracks;
    final pending =
        <
          ({
            Directory directory,
            String relativePath,
            bool hidden,
            bool insideNomedia,
          })
        >[
          (
            directory: root,
            relativePath: '',
            hidden: false,
            insideNomedia: false,
          ),
        ];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      try {
        await for (final entity in current.directory.list(followLinks: false)) {
          final name = _basename(entity.path);
          final relativePath = current.relativePath.isEmpty
              ? name
              : '${current.relativePath}/$name';
          if (entity is Directory) {
            if (SharedStorageScanScope.shouldDescendIntoRelativePath(
              relativePath,
            )) {
              final insideNomedia =
                  current.insideNomedia ||
                  await File(
                    '${entity.path}${Platform.pathSeparator}.nomedia',
                  ).exists();
              pending.add((
                directory: entity,
                relativePath: relativePath,
                hidden: current.hidden || name.startsWith('.'),
                insideNomedia: insideNomedia,
              ));
            }
            continue;
          }
          if (entity is! File ||
              !SharedStorageScanScope.shouldIncludeRelativePath(relativePath)) {
            continue;
          }
          if (!extensions.contains(_extension(name))) continue;
          try {
            final stat = await entity.stat();
            tracks.add(
              AudioTrack(
                path: entity.path,
                title: name,
                folder: _basename(entity.parent.path),
                size: stat.size,
                modifiedMilliseconds: stat.modified.millisecondsSinceEpoch,
                isHidden: current.hidden || name.startsWith('.'),
                isInsideNomedia: current.insideNomedia,
              ),
            );
          } on FileSystemException catch (error) {
            debugPrint(
              'Could not read audio metadata for ${entity.path}: $error',
            );
          }
        }
      } on FileSystemException catch (error) {
        if (current.relativePath.isEmpty) rethrow;
        debugPrint(
          'Could not scan audio folder ${current.directory.path}: $error',
        );
      }
    }
    tracks.sort((left, right) {
      final comparison = compareStorageNames(left.title, right.title);
      return comparison == 0
          ? compareStorageNames(left.path, right.path)
          : comparison;
    });
    return tracks;
  }

  @override
  Future<List<AudioTrack>?> loadAudioTracksSnapshot({
    required String driveId,
    required String drivePath,
  }) async {
    final support = await getApplicationSupportDirectory();
    final path = '${support.path}${Platform.pathSeparator}audio-library.json';
    return compute(_readAudioTracksSnapshot, (
      path: path,
      driveId: driveId,
      drivePath: drivePath,
    ));
  }

  @override
  Future<void> saveAudioTracksSnapshot({
    required String driveId,
    required String drivePath,
    required List<AudioTrack> tracks,
  }) async {
    final support = await getApplicationSupportDirectory();
    final path = '${support.path}${Platform.pathSeparator}audio-library.json';
    final normalizedRoot = _normalizeSnapshotPath(drivePath);
    final entries = <Map<String, Object?>>[];
    for (final track in tracks) {
      final normalizedPath = _normalizeSnapshotPath(track.path);
      if (!normalizedPath.startsWith('$normalizedRoot/')) {
        throw ArgumentError.value(
          track.path,
          'tracks',
          'The audio file is outside the cached drive.',
        );
      }
      entries.add({
        'relativePath': normalizedPath.substring(normalizedRoot.length + 1),
        'size': track.size,
        'modifiedMilliseconds': track.modifiedMilliseconds,
        'isHidden': track.isHidden,
        'isInsideNomedia': track.isInsideNomedia,
      });
    }
    await compute(_writeAudioTracksSnapshot, (
      path: path,
      driveId: driveId,
      drivePath: normalizedRoot,
      tracks: entries,
    ));
  }

  @override
  Future<void> synchronizeAudioLibrary(List<AudioTrack> tracks) async {
    final preferences = await SharedPreferences.getInstance();
    final previous = await _readAudioLibrarySnapshot(preferences);
    final labels = Map<String, AudioTrackLabel>.from(await audioTrackLabels());
    final current = <String, String>{};
    for (final track in tracks) {
      final path = track.path.replaceAll('\\', '/');
      final identity = '${track.size}:${track.modifiedMilliseconds}';
      current[path] = identity;
      if (previous[path] != identity || !labels.containsKey(path)) {
        labels[path] = AudioTrackLabel.newAudio;
      }
    }
    if (previous.isEmpty && current.isNotEmpty) {
      final recent = preferences.getStringList('audio.recentlyPlayed');
      final mostRecent = recent != null && recent.isNotEmpty
          ? recent.first.replaceAll('\\', '/')
          : null;
      if (mostRecent != null && current.containsKey(mostRecent)) {
        labels[mostRecent] = AudioTrackLabel.lastPlayed;
      }
    }
    await _saveAudioTrackLabels(preferences, labels);
    if (!await preferences.setString(
      'audio.librarySnapshot',
      jsonEncode({...previous, ...current}),
    )) {
      throw StateError('Could not save the Audio library snapshot.');
    }
  }

  @override
  Future<List<String>> recentlyPlayedPaths() async {
    final preferences = await SharedPreferences.getInstance();
    return preferences.getStringList('audio.recentlyPlayed') ?? const [];
  }

  @override
  Future<void> recordRecentlyPlayed(
    String path, {
    String? previousPath,
    bool previousCompleted = false,
  }) async {
    final preferences = await SharedPreferences.getInstance();
    final previous = preferences.getStringList('audio.recentlyPlayed') ?? [];
    final paths = [
      path,
      ...previous.where((item) => item != path),
    ].take(100).toList();
    if (!await preferences.setStringList('audio.recentlyPlayed', paths)) {
      throw StateError('Could not save audio playback history.');
    }
    final labels = Map<String, AudioTrackLabel>.from(await audioTrackLabels());
    final normalizedPath = path.replaceAll('\\', '/');
    final normalizedPreviousPath = previousPath?.replaceAll('\\', '/');
    for (final entry in labels.entries.toList()) {
      if (entry.key != normalizedPath &&
          entry.value == AudioTrackLabel.lastPlayed) {
        labels[entry.key] = AudioTrackLabel.inProgress;
      }
    }
    if (normalizedPreviousPath != null &&
        normalizedPreviousPath != normalizedPath) {
      if (previousCompleted) {
        labels[normalizedPreviousPath] = AudioTrackLabel.finished;
      } else if (labels[normalizedPreviousPath] == AudioTrackLabel.lastPlayed) {
        labels[normalizedPreviousPath] = AudioTrackLabel.inProgress;
      }
    }
    labels[normalizedPath] = AudioTrackLabel.lastPlayed;
    await _saveAudioTrackLabels(preferences, labels);
  }

  @override
  Future<void> markAudioPlaybackCompleted(String path) async {
    final preferences = await SharedPreferences.getInstance();
    final labels = Map<String, AudioTrackLabel>.from(await audioTrackLabels());
    labels[path.replaceAll('\\', '/')] = AudioTrackLabel.finished;
    await _saveAudioTrackLabels(preferences, labels);
  }

  @override
  Future<void> clearRecentlyPlayed() async {
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.remove('audio.recentlyPlayed')) {
      throw StateError('Could not clear audio playback history.');
    }
  }

  @override
  Future<Map<String, AudioTrackLabel>> audioTrackLabels() async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = preferences.getString('audio.labels');
    if (encoded == null || encoded.isEmpty) return <String, AudioTrackLabel>{};
    final decoded = jsonDecode(encoded);
    if (decoded is! Map) {
      throw const FormatException('The saved audio labels are invalid.');
    }
    final labels = <String, AudioTrackLabel>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw const FormatException('A saved audio label is invalid.');
      }
      final path = (entry.key as String).replaceAll('\\', '/');
      labels[path] = AudioTrackLabel.values.byName(entry.value as String);
    }
    return labels;
  }

  @override
  Future<void> setAudioTrackLabel(
    List<String> paths,
    AudioTrackLabel label,
  ) async {
    final preferences = await SharedPreferences.getInstance();
    final labels = Map<String, AudioTrackLabel>.from(await audioTrackLabels());
    final normalizedPaths = paths.map((path) => path.replaceAll('\\', '/'));
    if (label == AudioTrackLabel.lastPlayed && paths.length != 1) {
      throw ArgumentError(
        'Last played can only be assigned to one audio track at a time.',
      );
    }
    final targetPaths = normalizedPaths.toSet();
    if (label == AudioTrackLabel.lastPlayed) {
      for (final entry in labels.entries.toList()) {
        if (entry.value == AudioTrackLabel.lastPlayed &&
            !targetPaths.contains(entry.key)) {
          labels[entry.key] = AudioTrackLabel.inProgress;
        }
      }
    }
    for (final path in targetPaths) {
      labels[path] = label;
    }
    await _saveAudioTrackLabels(preferences, labels);
  }

  @override
  Future<void> moveAudioPathReferences(String oldPath, String newPath) async {
    final preferences = await SharedPreferences.getInstance();
    String remap(String path) {
      if (path == oldPath) return newPath;
      final prefix = oldPath.endsWith(Platform.pathSeparator)
          ? oldPath
          : '$oldPath${Platform.pathSeparator}';
      return path.startsWith(prefix)
          ? '$newPath${path.substring(oldPath.length)}'
          : path;
    }

    final recent = preferences.getStringList('audio.recentlyPlayed');
    if (recent != null &&
        !await preferences.setStringList(
          'audio.recentlyPlayed',
          recent.map(remap).toList(),
        )) {
      throw StateError('Could not update audio playback history.');
    }
    final playlists = await listPlaylists();
    if (playlists.isNotEmpty &&
        !await preferences.setString(
          'audio.playlists',
          jsonEncode([
            for (final playlist in playlists)
              AudioPlaylist(
                id: playlist.id,
                name: playlist.name,
                trackPaths: playlist.trackPaths.map(remap).toList(),
              ).toJson(),
          ]),
        )) {
      throw StateError('Could not update audio playlists.');
    }
    final labels = await audioTrackLabels();
    final moved = <String, AudioTrackLabel>{};
    for (final entry in labels.entries) {
      moved[remap(entry.key)] = entry.value;
    }
    if (labels.isNotEmpty) {
      await _saveAudioTrackLabels(preferences, moved);
    }
    final snapshot = await _readAudioLibrarySnapshot(preferences);
    if (snapshot.isNotEmpty &&
        !await preferences.setString(
          'audio.librarySnapshot',
          jsonEncode({
            for (final entry in snapshot.entries) remap(entry.key): entry.value,
          }),
        )) {
      throw StateError('Could not update the Audio library snapshot.');
    }
    final durations = Map<String, int?>.from(_durationCache);
    _durationCache
      ..clear()
      ..addAll({
        for (final entry in durations.entries) remap(entry.key): entry.value,
      });
  }

  @override
  Future<void> removeAudioPathReferences(
    String path, {
    required bool recursive,
  }) async {
    final preferences = await SharedPreferences.getInstance();
    bool shouldRemove(String candidate) =>
        candidate == path ||
        (recursive && candidate.startsWith('$path${Platform.pathSeparator}'));

    final recent = preferences.getStringList('audio.recentlyPlayed');
    if (recent != null &&
        !await preferences.setStringList(
          'audio.recentlyPlayed',
          recent.where((candidate) => !shouldRemove(candidate)).toList(),
        )) {
      throw StateError('Could not update audio playback history.');
    }
    final playlists = await listPlaylists();
    if (playlists.isNotEmpty &&
        !await preferences.setString(
          'audio.playlists',
          jsonEncode([
            for (final playlist in playlists)
              AudioPlaylist(
                id: playlist.id,
                name: playlist.name,
                trackPaths: playlist.trackPaths
                    .where((candidate) => !shouldRemove(candidate))
                    .toList(),
              ).toJson(),
          ]),
        )) {
      throw StateError('Could not update audio playlists.');
    }
    final labels = await audioTrackLabels();
    labels.removeWhere((candidate, _) => shouldRemove(candidate));
    _durationCache.removeWhere((candidate, _) => shouldRemove(candidate));
    await _saveAudioTrackLabels(preferences, labels);
    final snapshot = await _readAudioLibrarySnapshot(preferences);
    snapshot.removeWhere((candidate, _) => shouldRemove(candidate));
    if (!await preferences.setString(
      'audio.librarySnapshot',
      jsonEncode(snapshot),
    )) {
      throw StateError('Could not update the Audio library snapshot.');
    }
  }

  @override
  Future<List<AudioPlaylist>> listPlaylists() async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = preferences.getString('audio.playlists');
    if (encoded == null || encoded.isEmpty) return const [];
    final decoded = jsonDecode(encoded);
    if (decoded is! List) {
      throw const FormatException('The saved audio playlists are invalid.');
    }
    return decoded
        .map(
          (playlist) => playlist is Map
              ? AudioPlaylist.fromJson(playlist)
              : throw const FormatException(
                  'A saved audio playlist is invalid.',
                ),
        )
        .toList(growable: false);
  }

  @override
  Future<void> savePlaylist(AudioPlaylist playlist) async {
    final preferences = await SharedPreferences.getInstance();
    final playlists = await listPlaylists();
    final updated = [
      for (final item in playlists)
        if (item.id != playlist.id) item,
      playlist,
    ];
    if (!await preferences.setString(
      'audio.playlists',
      jsonEncode(updated.map((item) => item.toJson()).toList()),
    )) {
      throw StateError('Could not save the audio playlist.');
    }
  }

  @override
  Future<void> deletePlaylist(String id) async {
    final preferences = await SharedPreferences.getInstance();
    final playlists = await listPlaylists();
    if (!await preferences.setString(
      'audio.playlists',
      jsonEncode(
        playlists
            .where((playlist) => playlist.id != id)
            .map((item) => item.toJson())
            .toList(),
      ),
    )) {
      throw StateError('Could not delete the audio playlist.');
    }
  }

  @override
  Future<List<AudioTrack>> tracksInFolder(
    String path, {
    required Set<String> extensions,
    List<String>? orderedPaths,
    SortField sortField = SortField.name,
    SortOrder sortOrder = SortOrder.ascending,
  }) async {
    final folderPath = File(path).parent.path;
    final paths = orderedPaths;
    final source = <String>[];
    if (paths != null) {
      source.addAll(paths);
    } else {
      await for (final entity in Directory(
        folderPath,
      ).list(followLinks: false)) {
        if (entity is File) source.add(entity.path);
      }
    }
    if (!source.contains(path)) source.add(path);

    final tracks = <AudioTrack>[];
    for (final trackPath in source) {
      final name = _basename(trackPath);
      if (!extensions.contains(_extension(name))) continue;
      final file = File(trackPath);
      try {
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        tracks.add(
          AudioTrack(
            path: trackPath,
            title: name,
            folder: _basename(File(trackPath).parent.path),
            size: stat.size,
            modifiedMilliseconds: stat.modified.millisecondsSinceEpoch,
          ),
        );
      } on FileSystemException catch (error) {
        if (trackPath == path) rethrow;
        debugPrint('Skipping unavailable audio file $trackPath: $error');
      }
    }
    if (paths == null) {
      int compare(AudioTrack left, AudioTrack right) {
        final comparison = switch (sortField) {
          SortField.name => compareStorageNames(left.title, right.title),
          SortField.dateModified => left.modifiedMilliseconds.compareTo(
            right.modifiedMilliseconds,
          ),
          SortField.size => left.size.compareTo(right.size),
        };
        final ordered = comparison == 0
            ? compareStorageNames(left.title, right.title)
            : comparison;
        return (sortOrder == SortOrder.ascending ? ordered : -ordered);
      }

      tracks.sort(compare);
    }
    return tracks;
  }

  @override
  Future<List<AudioTrack>> tracksForPaths(List<String> paths) async {
    final tracks = <AudioTrack>[];
    for (final path in paths) {
      try {
        final file = File(path);
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) {
          debugPrint('Skipping unavailable audio playlist item: $path');
          continue;
        }
        tracks.add(
          AudioTrack(
            path: path,
            title: _basename(path),
            folder: _basename(file.parent.path),
            size: stat.size,
            modifiedMilliseconds: stat.modified.millisecondsSinceEpoch,
          ),
        );
      } on FileSystemException catch (error) {
        debugPrint('Skipping unavailable audio playlist item $path: $error');
      }
    }
    return tracks;
  }

  @override
  Future<void> play(
    List<AudioTrack> tracks,
    int currentIndex, {
    required String mode,
    bool preservePlayback = false,
  }) async {
    if (tracks.isEmpty || currentIndex < 0 || currentIndex >= tracks.length) {
      throw ArgumentError('The audio playlist or selected track is invalid');
    }
    await _methods.invokeMethod<void>('playQueue', {
      'tracks': tracks
          .map(
            (track) => {
              'path': track.path,
              'title': track.title,
              'folder': track.folder,
            },
          )
          .toList(growable: false),
      'currentIndex': currentIndex,
      'mode': mode,
      'preservePlayback': preservePlayback,
    });
  }

  @override
  Future<void> togglePlayback() =>
      _methods.invokeMethod<void>('togglePlayback');

  @override
  Future<void> seekTo(int positionMilliseconds) =>
      _methods.invokeMethod<void>('seekTo', positionMilliseconds);

  @override
  Future<void> setRepeatMode(AudioRepeatMode mode) =>
      _methods.invokeMethod<void>('setRepeatMode', mode.platformValue);

  @override
  Future<void> setPlaybackSpeed(double speed) =>
      _methods.invokeMethod<void>('setPlaybackSpeed', speed);

  @override
  Future<void> setVolume(double volume) =>
      _methods.invokeMethod<void>('setVolume', volume);

  @override
  Future<double> getMediaVolume() async {
    final volume = await _methods.invokeMethod<num>('getMediaVolume');
    if (volume == null) {
      throw StateError('Android did not return the media volume.');
    }
    return volume.toDouble();
  }

  @override
  Future<void> setMediaVolume(double volume) =>
      _methods.invokeMethod<void>('setMediaVolume', volume);

  @override
  Future<void> skipPrevious() => _methods.invokeMethod<void>('skipPrevious');

  @override
  Future<void> skipNext() => _methods.invokeMethod<void>('skipNext');

  @override
  Future<void> renameQueuedTrack(AudioTrack track) =>
      _methods.invokeMethod<void>('renameQueuedTrack', {
        'path': track.path,
        'title': track.title,
        'folder': track.folder,
      });

  @override
  Future<void> removeQueuedTrack(String path) =>
      _methods.invokeMethod<void>('removeQueuedTrack', path);

  @override
  Future<void> stop() => _methods.invokeMethod<void>('stopPlayback');

  void dispose() {
    unawaited(_subscription.cancel());
    unawaited(_states.close());
    unawaited(_audioLabelChanges.close());
  }

  void _onEvent(Object? event) {
    if (event is! Map) return;
    final payload = Map<Object?, Object?>.from(event);
    _states.add(_parseState(payload));
  }

  AudioPlaybackState _parseState(Map<Object?, Object?> payload) =>
      AudioPlaybackState(
        isPlaying: payload['isPlaying'] as bool? ?? false,
        isLoading: payload['isLoading'] as bool? ?? false,
        path: payload['path'] as String?,
        title: payload['title'] as String?,
        folder: payload['folder'] as String?,
        positionMilliseconds:
            (payload['positionMilliseconds'] as num?)?.toInt() ?? 0,
        durationMilliseconds:
            (payload['durationMilliseconds'] as num?)?.toInt() ?? 0,
        queueIndex: (payload['queueIndex'] as num?)?.toInt() ?? 0,
        queueLength: (payload['queueLength'] as num?)?.toInt() ?? 0,
        mode: payload['mode'] as String? ?? 'folder',
        error: payload['error'] as String?,
        isStopped: payload['isStopped'] as bool? ?? false,
        notificationTapped: payload['notificationTapped'] as bool? ?? false,
        isPlaybackCompleted: payload['isPlaybackCompleted'] as bool? ?? false,
        completedPath: payload['completedPath'] as String?,
        queuePaths: payload['queuePaths'] is List
            ? (payload['queuePaths'] as List).whereType<String>().toList(
                growable: false,
              )
            : const [],
        repeatMode: (payload['repeatMode'] as num?)?.toInt() ?? 0,
        playbackSpeed: (payload['playbackSpeed'] as num?)?.toDouble() ?? 1,
        volume: (payload['volume'] as num?)?.toDouble() ?? 1,
      );

  void _onStreamError(Object error, StackTrace stackTrace) {
    debugPrint('Audio player event stream failed: $error');
    _states.add(
      AudioPlaybackState(error: 'The audio player connection was interrupted'),
    );
  }

  String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.split('/').where((part) => part.isNotEmpty).lastOrNull ??
        path;
  }

  Future<Map<String, String>> _readAudioLibrarySnapshot(
    SharedPreferences preferences,
  ) async {
    final encoded = preferences.getString('audio.librarySnapshot');
    if (encoded == null || encoded.isEmpty) return {};
    final decoded = jsonDecode(encoded);
    if (decoded is! Map) {
      throw const FormatException(
        'The saved Audio library snapshot is invalid.',
      );
    }
    final snapshot = <String, String>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw const FormatException('A saved Audio library entry is invalid.');
      }
      snapshot[(entry.key as String).replaceAll('\\', '/')] =
          entry.value as String;
    }
    return snapshot;
  }

  Future<void> _saveAudioTrackLabels(
    SharedPreferences preferences,
    Map<String, AudioTrackLabel> labels,
  ) async {
    if (!await preferences.setString(
      'audio.labels',
      jsonEncode({
        for (final entry in labels.entries)
          entry.key.replaceAll('\\', '/'): entry.value.name,
      }),
    )) {
      throw StateError('Could not save audio labels.');
    }
    _audioLabelChanges.add(Map.unmodifiable(labels));
  }

  String _extension(String name) {
    final separator = name.lastIndexOf('.');
    return separator <= 0 ? '' : name.substring(separator).toLowerCase();
  }
}

String _normalizeSnapshotPath(String path) =>
    path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

List<AudioTrack>? _readAudioTracksSnapshot(
  ({String path, String driveId, String drivePath}) input,
) {
  final file = File(input.path);
  if (!file.existsSync()) return null;
  final normalizedRoot = _normalizeSnapshotPath(input.drivePath);
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map ||
      decoded['version'] != 1 ||
      decoded['driveId'] != input.driveId ||
      decoded['drivePath'] != normalizedRoot ||
      decoded['tracks'] is! List) {
    throw const FormatException('The saved audio library cache is invalid.');
  }
  final tracks = <AudioTrack>[];
  for (final item in decoded['tracks'] as List) {
    if (item is! Map ||
        item['relativePath'] is! String ||
        item['size'] is! int ||
        item['modifiedMilliseconds'] is! int ||
        item['isHidden'] is! bool ||
        item['isInsideNomedia'] is! bool) {
      throw const FormatException('A saved audio cache entry is invalid.');
    }
    final relativePath = (item['relativePath'] as String).replaceAll('\\', '/');
    if (relativePath.isEmpty ||
        relativePath.startsWith('/') ||
        relativePath.split('/').contains('..')) {
      throw const FormatException('A saved audio cache path is invalid.');
    }
    final path =
        '$normalizedRoot${Platform.pathSeparator}'
        '${relativePath.replaceAll('/', Platform.pathSeparator)}';
    final title = relativePath.split('/').last;
    final folder = _normalizeSnapshotPath(
      File(path).parent.path,
    ).split('/').last;
    tracks.add(
      AudioTrack(
        path: path,
        title: title,
        folder: folder,
        size: item['size'] as int,
        modifiedMilliseconds: item['modifiedMilliseconds'] as int,
        isHidden: item['isHidden'] as bool,
        isInsideNomedia: item['isInsideNomedia'] as bool,
      ),
    );
  }
  return tracks;
}

void _writeAudioTracksSnapshot(
  ({
    String path,
    String driveId,
    String drivePath,
    List<Map<String, Object?>> tracks,
  })
  input,
) {
  final file = File(input.path);
  final temporary = File('${file.path}.tmp');
  temporary.writeAsStringSync(
    jsonEncode({
      'version': 1,
      'driveId': input.driveId,
      'drivePath': input.drivePath,
      'tracks': input.tracks,
    }),
    flush: true,
  );
  if (file.existsSync()) file.deleteSync();
  temporary.renameSync(file.path);
}
