import '../entities/file_item_properties.dart';

abstract interface class FileOperationsRepository {
  Future<FileItemProperties> getProperties(String path);

  Future<String> renamePath(String path, String newName);

  Future<void> deletePath(String path);

  Future<bool> pathExists(String path);

  Future<void> copyPath({
    required String sourcePath,
    required String destinationDirectory,
    required String targetName,
    required bool replaceExisting,
  });
}
