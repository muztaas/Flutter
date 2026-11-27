import 'dart:io';

import '../../../domain/entities/file_item_properties.dart';
import '../../../domain/repositories/file_operations_repository.dart';

class AndroidFileOperationsRepository implements FileOperationsRepository {
  @override
  Future<FileItemProperties> getProperties(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException('The item is no longer available', path);
    }
    if (type == FileSystemEntityType.file) {
      final stat = await File(path).stat();
      return FileItemProperties(
        isDirectory: false,
        fileCount: 1,
        folderCount: 0,
        otherItemCount: 0,
        totalBytes: stat.size,
        modified: stat.modified,
      );
    }
    if (type != FileSystemEntityType.directory) {
      final stat = await FileStat.stat(path);
      return FileItemProperties(
        isDirectory: false,
        fileCount: 0,
        folderCount: 0,
        otherItemCount: 1,
        totalBytes: 0,
        modified: stat.modified,
      );
    }

    var fileCount = 0;
    var folderCount = 0;
    var otherItemCount = 0;
    var totalBytes = 0;
    DateTime? modified;
    final pending = <Directory>[Directory(path)];
    while (pending.isNotEmpty) {
      final directory = pending.removeLast();
      final stat = await directory.stat();
      if (modified == null || stat.modified.isAfter(modified)) {
        modified = stat.modified;
      }
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is Directory) {
          folderCount++;
          pending.add(entity);
        } else if (entity is File) {
          fileCount++;
          final fileStat = await entity.stat();
          totalBytes += fileStat.size;
          if (modified == null || fileStat.modified.isAfter(modified)) {
            modified = fileStat.modified;
          }
        } else {
          otherItemCount++;
        }
      }
    }
    return FileItemProperties(
      isDirectory: true,
      fileCount: fileCount,
      folderCount: folderCount,
      otherItemCount: otherItemCount,
      totalBytes: totalBytes,
      modified: modified,
    );
  }

  @override
  Future<String> renamePath(String path, String newName) async {
    if (newName.trim().isEmpty ||
        newName.contains('/') ||
        newName.contains('\\') ||
        newName == '.' ||
        newName == '..') {
      throw ArgumentError.value(newName, 'newName', 'Invalid file name.');
    }
    final separator = path.lastIndexOf(Platform.pathSeparator);
    final parent = separator < 0 ? '' : path.substring(0, separator + 1);
    final targetPath = '$parent$newName';
    if (targetPath == path) return path;
    if (await pathExists(targetPath)) {
      throw FileSystemException(
        'A file with this name already exists',
        targetPath,
      );
    }
    final type = await FileSystemEntity.type(path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        await File(path).rename(targetPath);
      case FileSystemEntityType.directory:
        await Directory(path).rename(targetPath);
      case FileSystemEntityType.link:
        await Link(path).rename(targetPath);
      case FileSystemEntityType.notFound:
      default:
        throw FileSystemException('The item is no longer available', path);
    }
    return targetPath;
  }

  @override
  Future<void> deletePath(String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        await File(path).delete();
      case FileSystemEntityType.directory:
        await Directory(path).delete(recursive: true);
      case FileSystemEntityType.link:
        await Link(path).delete();
      case FileSystemEntityType.notFound:
      default:
        throw FileSystemException('The item is no longer available', path);
    }
  }

  @override
  Future<bool> pathExists(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  @override
  Future<void> copyPath({
    required String sourcePath,
    required String destinationDirectory,
    required String targetName,
    required bool replaceExisting,
  }) async {
    if (targetName.trim().isEmpty ||
        targetName.contains('/') ||
        targetName.contains('\\') ||
        targetName == '.' ||
        targetName == '..') {
      throw ArgumentError.value(targetName, 'targetName', 'Invalid file name.');
    }
    final targetPath =
        '$destinationDirectory${Platform.pathSeparator}$targetName';
    final type = await FileSystemEntity.type(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException('The item is no longer available', sourcePath);
    }
    final sourceIsDirectory = type == FileSystemEntityType.directory;
    final normalizedSource = _normalize(sourcePath);
    final normalizedTarget = _normalize(targetPath);
    if (normalizedTarget == normalizedSource ||
        (sourceIsDirectory &&
            normalizedTarget.startsWith('$normalizedSource/'))) {
      throw FileSystemException(
        'An item cannot be copied onto itself or into one of its subfolders',
        targetPath,
      );
    }
    final targetExists = await pathExists(targetPath);
    if (targetExists) {
      if (!replaceExisting) {
        throw FileSystemException(
          'A file with this name already exists',
          targetPath,
        );
      }
    }
    final stagingPath =
        '$destinationDirectory${Platform.pathSeparator}'
        '.audio-copy-${DateTime.now().microsecondsSinceEpoch}';
    try {
      await _copyEntity(sourcePath, stagingPath);
      if (targetExists) await deletePath(targetPath);
      if (sourceIsDirectory) {
        await Directory(stagingPath).rename(targetPath);
      } else {
        await File(stagingPath).rename(targetPath);
      }
    } catch (_) {
      if (await pathExists(stagingPath)) {
        await deletePath(stagingPath);
      }
      rethrow;
    }
  }

  Future<void> _copyEntity(String sourcePath, String targetPath) async {
    final type = await FileSystemEntity.type(sourcePath, followLinks: false);
    if (type == FileSystemEntityType.file) {
      await File(sourcePath).copy(targetPath);
      return;
    }
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException('Unsupported item type', sourcePath);
    }
    final target = Directory(targetPath);
    await target.create(recursive: true);
    await for (final child in Directory(sourcePath).list(followLinks: false)) {
      final name = child.path
          .split(Platform.pathSeparator)
          .where((part) => part.isNotEmpty)
          .last;
      await _copyEntity(
        child.path,
        '$targetPath${Platform.pathSeparator}$name',
      );
    }
  }

  String _normalize(String path) =>
      path.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
}
