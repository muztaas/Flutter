class FileItemProperties {
  const FileItemProperties({
    required this.isDirectory,
    required this.fileCount,
    required this.folderCount,
    required this.otherItemCount,
    required this.totalBytes,
    this.modified,
  });

  final bool isDirectory;
  final int fileCount;
  final int folderCount;
  final int otherItemCount;
  final int totalBytes;
  final DateTime? modified;
}
