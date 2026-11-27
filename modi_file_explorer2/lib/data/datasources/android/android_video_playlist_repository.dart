import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/filesystem/file_change_notifier.dart';
import '../../../domain/entities/storage_device.dart';
import '../../../domain/entities/video_playlist.dart';
import '../../../domain/repositories/storage_repository.dart';
import '../../../domain/repositories/video_playlist_repository.dart';

class AndroidVideoPlaylistRepository implements VideoPlaylistRepository {
  AndroidVideoPlaylistRepository(this._storageRepository, {this.onChanged}) {
    _fileChanges = FileChangeNotifier.instance.changes.listen((event) {
      unawaited(_applyFileChanges(event));
    });
  }

  final StorageRepository _storageRepository;
  final VoidCallback? onChanged;
  late final StreamSubscription<FileChangeEvent> _fileChanges;
  final List<VideoPlaylist> _playlists = [];
  Future<void>? _loadFuture;
  Future<void> _writes = Future<void>.value();
  int _nextId = 0;

  Future<void> _load() => _loadFuture ??= _read();

  Future<void> _read() async {
    final file = await _storeFile();
    if (!await file.exists()) return;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, dynamic> || decoded['playlists'] is! List) {
      throw const FormatException('The saved video playlists are invalid.');
    }
    final loadedPlaylists = <VideoPlaylist>[];
    var invalidPlaylistCount = 0;
    for (final rawPlaylist in decoded['playlists']! as List) {
      try {
        if (rawPlaylist is! Map) {
          throw const FormatException('A saved video playlist is invalid.');
        }
        loadedPlaylists.add(
          VideoPlaylist.fromJson(Map<String, Object?>.from(rawPlaylist)),
        );
      } on FormatException catch (error) {
        invalidPlaylistCount++;
        debugPrint('Skipped an invalid saved video playlist: $error');
      } on TypeError catch (error) {
        invalidPlaylistCount++;
        debugPrint('Skipped an invalid saved video playlist: $error');
      }
    }
    _playlists
      ..clear()
      ..addAll(loadedPlaylists);
    if (invalidPlaylistCount > 0) {
      debugPrint(
        'Removed $invalidPlaylistCount invalid saved video playlist(s).',
      );
      try {
        await _persist();
      } catch (error, stackTrace) {
        debugPrint(
          'Could not clean invalid saved video playlists: $error\n$stackTrace',
        );
      }
    }
  }

  Future<File> _storeFile() async {
    final support = await getApplicationSupportDirectory();
    return File('${support.path}${Platform.pathSeparator}video-playlists.json');
  }

  @override
  Future<List<VideoPlaylist>> list() async {
    await _load();
    return List<VideoPlaylist>.unmodifiable(_playlists);
  }

  @override
  Future<VideoPlaylist> create({
    required String name,
    required List<VideoPlaylistEntry> videos,
    bool isTemporary = false,
    String? currentDriveId,
    String? currentRelativePath,
    int positionMilliseconds = 0,
  }) async {
    await _load();
    final previous = List<VideoPlaylist>.of(_playlists);
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Playlist name cannot be empty.');
    }
    final playlist = VideoPlaylist(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_nextId++}',
      name: _uniqueName(cleanName, exceptId: null),
      videos: List.unmodifiable(videos),
      isTemporary: isTemporary,
      currentDriveId: currentDriveId,
      currentRelativePath: currentRelativePath,
      positionMilliseconds: positionMilliseconds,
    );
    _playlists.add(playlist);
    await _persistAfterMutation(previous);
    return playlist;
  }

  @override
  Future<void> save(VideoPlaylist playlist) async {
    await _load();
    final previous = List<VideoPlaylist>.of(_playlists);
    final index = _playlists.indexWhere((item) => item.id == playlist.id);
    if (index < 0) {
      throw StateError('The playlist "${playlist.name}" no longer exists.');
    }
    final currentIsInPlaylist = playlist.videos.any(
      (video) =>
          video.driveId == playlist.currentDriveId &&
          video.relativePath == playlist.currentRelativePath,
    );
    final normalizedPlaylist = currentIsInPlaylist
        ? playlist
        : playlist.copyWith(
            currentDriveId: playlist.videos.firstOrNull?.driveId,
            currentRelativePath: playlist.videos.firstOrNull?.relativePath,
            clearCurrentVideo: playlist.videos.isEmpty,
            positionMilliseconds: 0,
          );
    _playlists[index] = normalizedPlaylist.copyWith(
      name: _uniqueName(playlist.name, exceptId: playlist.id),
      videos: List.unmodifiable(normalizedPlaylist.videos),
    );
    await _persistAfterMutation(previous);
  }

  @override
  Future<VideoPlaylist> rename(String id, String name) async {
    await _load();
    final previous = List<VideoPlaylist>.of(_playlists);
    final index = _playlists.indexWhere((playlist) => playlist.id == id);
    if (index < 0) throw StateError('The playlist no longer exists.');
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Playlist name cannot be empty.');
    }
    final updated = _playlists[index].copyWith(
      name: _uniqueName(cleanName, exceptId: id),
    );
    _playlists[index] = updated;
    await _persistAfterMutation(previous);
    return updated;
  }

  @override
  Future<void> remove(String id) async {
    await _load();
    final previous = List<VideoPlaylist>.of(_playlists);
    _playlists.removeWhere((playlist) => playlist.id == id);
    await _persistAfterMutation(previous);
  }

  @override
  Future<void> updateVideoPath({
    required String driveId,
    required String oldRelativePath,
    String? newRelativePath,
    String? newDriveId,
  }) async {
    await _load();
    final previous = List<VideoPlaylist>.of(_playlists);
    var changed = false;
    for (var index = _playlists.length - 1; index >= 0; index--) {
      final playlist = _playlists[index];
      final updatedVideos = <VideoPlaylistEntry>[];
      var currentDriveId = playlist.currentDriveId;
      var currentRelativePath = playlist.currentRelativePath;
      var playlistChanged = false;
      var currentVideoDeleted = false;
      for (final video in playlist.videos) {
        final matches =
            video.driveId == driveId &&
            _pathIsInside(video.relativePath, oldRelativePath);
        if (matches && newRelativePath == null) {
          changed = true;
          playlistChanged = true;
          continue;
        }
        final relativePath = matches
            ? _replacePrefix(
                video.relativePath,
                oldRelativePath,
                newRelativePath!,
              )
            : video.relativePath;
        final targetDriveId = matches ? newDriveId ?? driveId : video.driveId;
        updatedVideos.add(
          relativePath == video.relativePath && targetDriveId == video.driveId
              ? video
              : VideoPlaylistEntry(
                  driveId: targetDriveId,
                  relativePath: relativePath,
                ),
        );
        if (relativePath != video.relativePath ||
            targetDriveId != video.driveId) {
          changed = true;
          playlistChanged = true;
        }
      }
      if (currentDriveId == driveId &&
          _pathIsInside(currentRelativePath, oldRelativePath)) {
        if (newRelativePath == null) {
          currentVideoDeleted = true;
          currentDriveId = updatedVideos.isEmpty
              ? null
              : updatedVideos.first.driveId;
          currentRelativePath = updatedVideos.isEmpty
              ? null
              : updatedVideos.first.relativePath;
        } else {
          currentRelativePath = _replacePrefix(
            currentRelativePath!,
            oldRelativePath,
            newRelativePath,
          );
          currentDriveId = newDriveId ?? driveId;
        }
        changed = true;
        playlistChanged = true;
      }
      if (playlist.isTemporary && updatedVideos.isEmpty) {
        _playlists.removeAt(index);
        changed = true;
      } else if (playlistChanged) {
        _playlists[index] = playlist.copyWith(
          videos: updatedVideos,
          currentDriveId: currentDriveId,
          currentRelativePath: currentRelativePath,
          clearCurrentVideo:
              currentDriveId == null && currentRelativePath == null,
          positionMilliseconds: currentVideoDeleted
              ? 0
              : playlist.positionMilliseconds,
        );
      }
    }
    if (changed) await _persistAfterMutation(previous);
  }

  String _uniqueName(String requested, {required String? exceptId}) {
    final baseName = requested.trim();
    final names = _playlists
        .where((playlist) => playlist.id != exceptId)
        .map((playlist) => playlist.name.toLowerCase())
        .toSet();
    if (!names.contains(baseName.toLowerCase())) return baseName;
    for (var suffix = 1; ; suffix++) {
      final candidate = '$baseName ($suffix)';
      if (!names.contains(candidate.toLowerCase())) return candidate;
    }
  }

  bool _pathIsInside(String? path, String prefix) =>
      path == prefix || (path?.startsWith('$prefix/') ?? false);

  String _replacePrefix(String path, String oldPrefix, String newPrefix) =>
      path == oldPrefix
      ? newPrefix
      : '$newPrefix${path.substring(oldPrefix.length)}';

  Future<void> _applyFileChanges(FileChangeEvent event) async {
    try {
      final drives = await _storageRepository.listStorageDevices(
        includeUsage: false,
      );
      for (final change in event.changes) {
        switch (change.kind) {
          case FileChangeKind.renamed:
            final oldPath = change.oldPath;
            final newPath = change.newPath;
            if (oldPath == null || newPath == null) continue;
            final oldLocation = _locationForPath(drives, oldPath);
            final newLocation = _locationForPath(drives, newPath);
            if (oldLocation == null || newLocation == null) {
              continue;
            }
            await updateVideoPath(
              driveId: oldLocation.$1.id,
              oldRelativePath: oldLocation.$2,
              newRelativePath: newLocation.$2,
              newDriveId: newLocation.$1.id,
            );
            break;
          case FileChangeKind.deleted:
            final path = change.path;
            if (path == null) continue;
            final location = _locationForPath(drives, path);
            if (location == null) continue;
            await updateVideoPath(
              driveId: location.$1.id,
              oldRelativePath: location.$2,
            );
            break;
          case FileChangeKind.created:
          case FileChangeKind.modified:
          case FileChangeKind.refreshRequired:
            continue;
        }
      }
    } catch (error, stackTrace) {
      debugPrint(
        'Could not update playlists after a file change: $error\n$stackTrace',
      );
    }
  }

  (StorageDevice, String)? _locationForPath(
    List<StorageDevice> drives,
    String path,
  ) {
    final normalizedPath = _normalize(path);
    final orderedDrives = List<StorageDevice>.of(drives)
      ..sort((left, right) => right.path.length.compareTo(left.path.length));
    for (final drive in orderedDrives) {
      final root = _normalize(drive.path);
      if (normalizedPath.startsWith('$root/')) {
        return (drive, normalizedPath.substring(root.length + 1));
      }
      if (normalizedPath == root) return (drive, '');
    }
    return null;
  }

  String _normalize(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');

  Future<void> _persist() async {
    final encoded = jsonEncode({
      'version': 1,
      'playlists': _playlists.map((playlist) => playlist.toJson()).toList(),
    });
    final write = _writes.then((_) async {
      final file = await _storeFile();
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(encoded, flush: true);
      await temporary.rename(file.path);
      onChanged?.call();
    });
    _writes = write.catchError((Object error, StackTrace stackTrace) {
      debugPrint('Could not persist video playlists: $error');
    });
    return write;
  }

  Future<void> _persistAfterMutation(List<VideoPlaylist> previous) async {
    try {
      await _persist();
    } catch (_) {
      _playlists
        ..clear()
        ..addAll(previous);
      rethrow;
    }
  }

  Future<void> dispose() => _fileChanges.cancel();
}
