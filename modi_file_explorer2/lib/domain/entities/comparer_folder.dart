const comparerFolderRowLimit = 25000;

enum ComparerFolderStatus {
  identical,
  different,
  onlyLeft,
  onlyRight,
  newerLeft,
  newerRight,
}

enum ComparerFolderMode { quick, content }

enum ComparerFolderFilter { all, differences, onlyLeft, onlyRight, identical }

class ComparerFolderOptions {
  const ComparerFolderOptions({
    this.includeSubfolders = true,
    this.ignoreHidden = false,
    this.ignoreCase = false,
    this.excludePatterns = const ['*.tmp'],
  });

  final bool includeSubfolders;
  final bool ignoreHidden;
  final bool ignoreCase;
  final List<String> excludePatterns;

  Map<String, Object?> toJson() => {
    'includeSubfolders': includeSubfolders,
    'ignoreHidden': ignoreHidden,
    'ignoreCase': ignoreCase,
    'excludePatterns': excludePatterns,
  };
}

class ComparerFolderEntry {
  const ComparerFolderEntry({
    required this.relativePath,
    required this.isDirectory,
    required this.status,
    required this.depth,
    this.ambiguous = false,
    this.leftPath,
    this.rightPath,
    this.leftSize,
    this.rightSize,
    this.leftModified,
    this.rightModified,
    this.leftFileCount = 0,
    this.rightFileCount = 0,
    this.leftFolderCount = 0,
    this.rightFolderCount = 0,
  });

  final String relativePath;
  final bool isDirectory;
  final ComparerFolderStatus status;
  final int depth;
  final bool ambiguous;
  final String? leftPath;
  final String? rightPath;
  final int? leftSize;
  final int? rightSize;
  final DateTime? leftModified;
  final DateTime? rightModified;
  final int leftFileCount;
  final int rightFileCount;
  final int leftFolderCount;
  final int rightFolderCount;

  ComparerFolderEntry copyWith({ComparerFolderStatus? status}) =>
      ComparerFolderEntry(
        relativePath: relativePath,
        isDirectory: isDirectory,
        status: status ?? this.status,
        depth: depth,
        ambiguous: ambiguous,
        leftPath: leftPath,
        rightPath: rightPath,
        leftSize: leftSize,
        rightSize: rightSize,
        leftModified: leftModified,
        rightModified: rightModified,
        leftFileCount: leftFileCount,
        rightFileCount: rightFileCount,
        leftFolderCount: leftFolderCount,
        rightFolderCount: rightFolderCount,
      );

  Map<String, Object?> toJson() => {
    'relativePath': relativePath,
    'isDirectory': isDirectory,
    'status': status.name,
    'depth': depth,
    'ambiguous': ambiguous,
    'leftPath': leftPath,
    'rightPath': rightPath,
    'leftSize': leftSize,
    'rightSize': rightSize,
    'leftModified': leftModified?.toIso8601String(),
    'rightModified': rightModified?.toIso8601String(),
    'leftFileCount': leftFileCount,
    'rightFileCount': rightFileCount,
    'leftFolderCount': leftFolderCount,
    'rightFolderCount': rightFolderCount,
  };

  static ComparerFolderEntry fromJson(Map value) => ComparerFolderEntry(
    relativePath: value['relativePath']! as String,
    isDirectory: value['isDirectory']! as bool,
    status: ComparerFolderStatus.values.byName(value['status']! as String),
    depth: value['depth']! as int,
    ambiguous: value['ambiguous'] as bool? ?? false,
    leftPath: value['leftPath'] as String?,
    rightPath: value['rightPath'] as String?,
    leftSize: value['leftSize'] as int?,
    rightSize: value['rightSize'] as int?,
    leftModified: value['leftModified'] == null
        ? null
        : DateTime.parse(value['leftModified']! as String),
    rightModified: value['rightModified'] == null
        ? null
        : DateTime.parse(value['rightModified']! as String),
    leftFileCount: value['leftFileCount'] as int? ?? 0,
    rightFileCount: value['rightFileCount'] as int? ?? 0,
    leftFolderCount: value['leftFolderCount'] as int? ?? 0,
    rightFolderCount: value['rightFolderCount'] as int? ?? 0,
  );
}

class ComparerFolderScanSummary {
  const ComparerFolderScanSummary({
    required this.leftSize,
    required this.rightSize,
    required this.leftModified,
    required this.rightModified,
    required this.leftFileCount,
    required this.rightFileCount,
    required this.leftFolderCount,
    required this.rightFolderCount,
    required this.emittedEntryCount,
    required this.truncated,
    required this.totalsComplete,
  });

  final int leftSize;
  final int rightSize;
  final DateTime? leftModified;
  final DateTime? rightModified;
  final int leftFileCount;
  final int rightFileCount;
  final int leftFolderCount;
  final int rightFolderCount;
  final int emittedEntryCount;
  final bool truncated;
  final bool totalsComplete;
}

class ComparerFolderContentPair {
  const ComparerFolderContentPair({
    required this.relativePath,
    required this.leftPath,
    required this.rightPath,
    required this.size,
  });

  final String relativePath;
  final String leftPath;
  final String rightPath;
  final int size;

  Map<String, Object?> toJson() => {
    'relativePath': relativePath,
    'leftPath': leftPath,
    'rightPath': rightPath,
    'size': size,
  };
}
