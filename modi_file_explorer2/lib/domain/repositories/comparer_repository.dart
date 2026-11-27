import 'dart:typed_data';

import '../entities/comparer_diff.dart';
import '../entities/comparer_folder.dart';
import '../entities/comparer_source.dart';
import '../entities/file_system_entry.dart';
import '../entities/storage_device.dart';

abstract class ComparerRepository {
  ComparerTask<ComparerItemOverview> inspect(
    ComparerSource source, {
    required void Function(ComparerProgress progress) onProgress,
  });

  Future<List<StorageDevice>> listStorageDevices();

  Future<List<FileSystemEntry>> listDirectory(String path);

  ComparerTask<bool> sameFileContent(
    String leftPath,
    String rightPath, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<bool> sameFileTextContent(
    String filePath,
    String text, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<String> hashFile(
    String path, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<String> hashText(
    String text, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<bool> sameTextContent(
    String left,
    String right, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<ComparerTextDiffResult> compareText(
    ComparerSource left,
    ComparerSource right,
    ComparerTextOptions options, {
    required bool firstPartOnly,
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<ComparerBinaryDiffResult> compareBinary(
    String leftPath,
    String rightPath, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<Uint8List> readBinaryWindow(String path, int offset, int length);

  ComparerTask<ComparerFolderScanSummary> compareFolders(
    String leftRoot,
    String rightRoot,
    ComparerFolderOptions options, {
    required void Function(List<ComparerFolderEntry> entries) onEntries,
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<Map<String, bool>> compareFolderContent(
    List<ComparerFolderContentPair> pairs, {
    required void Function(ComparerProgress progress) onProgress,
  });

  ComparerTask<String> saveFolderReport(
    String destinationFolder,
    List<ComparerFolderEntry> entries, {
    required bool csv,
  });
}
