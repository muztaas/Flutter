import 'comparer_diff.dart';

enum ComparerSourceKind { file, folder, text }

class ComparerSource {
  const ComparerSource.file(this.path)
    : kind = ComparerSourceKind.file,
      text = null;

  const ComparerSource.folder(this.path)
    : kind = ComparerSourceKind.folder,
      text = null;

  const ComparerSource.text(this.text)
    : kind = ComparerSourceKind.text,
      path = null;

  const ComparerSource.historyText()
    : kind = ComparerSourceKind.text,
      path = null,
      text = null;

  final ComparerSourceKind kind;
  final String? path;
  final String? text;

  String get name => switch (kind) {
    ComparerSourceKind.file || ComparerSourceKind.folder =>
      path!
              .replaceAll('\\', '/')
              .split('/')
              .where((part) => part.isNotEmpty)
              .lastOrNull ??
          path!,
    ComparerSourceKind.text => 'Pasted text',
  };

  String get displayPath => path ?? 'Pasted text';

  Map<String, Object?> toHistoryJson() => {'kind': kind.name, 'path': path};

  static ComparerSource? fromHistoryJson(Object? value) {
    if (value is! Map) return null;
    final kind = ComparerSourceKind.values
        .where((candidate) => candidate.name == value['kind'])
        .firstOrNull;
    final path = value['path'];
    if (kind == null || path != null && path is! String) return null;
    return switch (kind) {
      ComparerSourceKind.file =>
        path is String ? ComparerSource.file(path) : null,
      ComparerSourceKind.folder =>
        path is String ? ComparerSource.folder(path) : null,
      ComparerSourceKind.text => const ComparerSource.historyText(),
    };
  }
}

class ComparerRecentComparison {
  const ComparerRecentComparison({required this.left, required this.right});

  final ComparerSource left;
  final ComparerSource right;

  Map<String, Object?> toJson() => {
    'left': left.toHistoryJson(),
    'right': right.toHistoryJson(),
  };

  static ComparerRecentComparison? fromJson(Object? value) {
    if (value is! Map) return null;
    final left = ComparerSource.fromHistoryJson(value['left']);
    final right = ComparerSource.fromHistoryJson(value['right']);
    if (left == null || right == null) return null;
    return ComparerRecentComparison(left: left, right: right);
  }
}

class ComparerItemOverview {
  const ComparerItemOverview({
    required this.name,
    required this.path,
    required this.extension,
    required this.detectedType,
    required this.sizeBytes,
    required this.modified,
    required this.isHidden,
    this.contentKind,
    this.encoding,
    this.fileCount,
    this.folderCount,
  });

  final String name;
  final String path;
  final String extension;
  final String detectedType;
  final int sizeBytes;
  final DateTime? modified;
  final bool isHidden;
  final ComparerContentKind? contentKind;
  final String? encoding;
  final int? fileCount;
  final int? folderCount;
}

class ComparerProgress {
  const ComparerProgress({
    required this.completedBytes,
    this.totalBytes,
    this.completedItems,
    this.totalItems,
  });

  final int completedBytes;
  final int? totalBytes;
  final int? completedItems;
  final int? totalItems;

  double? get fraction {
    if (totalBytes != null && totalBytes! > 0) {
      return (completedBytes / totalBytes!).clamp(0, 1);
    }
    if (totalItems != null && totalItems! > 0 && completedItems != null) {
      return (completedItems! / totalItems!).clamp(0, 1);
    }
    return null;
  }
}

class ComparerCancelledException implements Exception {
  const ComparerCancelledException();
}

class ComparerTask<T> {
  ComparerTask(this.result, this._cancel);

  final Future<T> result;
  final void Function() _cancel;

  void cancel() => _cancel();
}
