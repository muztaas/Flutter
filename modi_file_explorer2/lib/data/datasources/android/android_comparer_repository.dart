import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../../domain/entities/comparer_diff.dart';
import '../../../domain/entities/comparer_folder.dart';
import '../../../domain/entities/comparer_source.dart';
import '../../../domain/entities/file_system_entry.dart';
import '../../../domain/entities/storage_device.dart';
import '../../../domain/repositories/comparer_repository.dart';
import '../../../domain/repositories/storage_repository.dart';

class AndroidComparerRepository implements ComparerRepository {
  AndroidComparerRepository(this._storageRepository);

  final StorageRepository _storageRepository;

  @override
  ComparerTask<ComparerItemOverview> inspect(
    ComparerSource source, {
    required void Function(ComparerProgress progress) onProgress,
  }) {
    if (source.kind == ComparerSourceKind.text) {
      return _runTask(
        'inspectText',
        [source.text ?? ''],
        onProgress: onProgress,
        decode: (value) {
          final data = value! as Map;
          return ComparerItemOverview(
            name: 'Pasted text',
            path: 'Pasted text',
            extension: '',
            detectedType: 'Text',
            sizeBytes: data['sizeBytes']! as int,
            modified: null,
            isHidden: false,
            contentKind: ComparerContentKind.text,
            encoding: 'UTF-8',
          );
        },
      );
    }

    return _runTask(
      'inspect',
      [source.path!, source.kind.name],
      onProgress: onProgress,
      decode: (value) {
        final data = value! as Map;
        return ComparerItemOverview(
          name: data['name']! as String,
          path: data['path']! as String,
          extension: data['extension']! as String,
          detectedType: data['detectedType']! as String,
          sizeBytes: data['sizeBytes']! as int,
          modified: data['modified'] == null
              ? null
              : DateTime.parse(data['modified']! as String),
          isHidden: data['isHidden']! as bool,
          contentKind: data['contentKind'] == null
              ? null
              : ComparerContentKind.values.byName(
                  data['contentKind']! as String,
                ),
          encoding: data['encoding'] as String?,
          fileCount: data['fileCount'] as int?,
          folderCount: data['folderCount'] as int?,
        );
      },
    );
  }

  @override
  Future<List<StorageDevice>> listStorageDevices() =>
      _storageRepository.listStorageDevices(includeUsage: false);

  @override
  Future<List<FileSystemEntry>> listDirectory(String path) =>
      _storageRepository.listDirectory(path);

  @override
  ComparerTask<bool> sameFileContent(
    String leftPath,
    String rightPath, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'sameFiles',
    [leftPath, rightPath],
    onProgress: onProgress,
    decode: (value) => value! as bool,
  );

  @override
  ComparerTask<bool> sameFileTextContent(
    String filePath,
    String text, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'sameFileText',
    [filePath, text],
    onProgress: onProgress,
    decode: (value) => value! as bool,
  );

  @override
  ComparerTask<String> hashFile(
    String path, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'hashFile',
    [path],
    onProgress: onProgress,
    decode: (value) => value! as String,
  );

  @override
  ComparerTask<String> hashText(
    String text, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'hashText',
    [text],
    onProgress: onProgress,
    decode: (value) => value! as String,
  );

  @override
  ComparerTask<bool> sameTextContent(
    String left,
    String right, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'sameText',
    [left, right],
    onProgress: onProgress,
    decode: (value) => value! as bool,
  );

  @override
  ComparerTask<ComparerTextDiffResult> compareText(
    ComparerSource left,
    ComparerSource right,
    ComparerTextOptions options, {
    required bool firstPartOnly,
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'textDiff',
    [
      {
        'left': _sourceJson(left),
        'right': _sourceJson(right),
        'options': options.toJson(),
        'firstPartOnly': firstPartOnly,
      },
    ],
    onProgress: onProgress,
    decode: (value) {
      final data = value! as Map;
      final rawRows = data['rows']! as List;
      return ComparerTextDiffResult(
        leftLines: (data['leftLines']! as List).cast<String>(),
        rightLines: (data['rightLines']! as List).cast<String>(),
        rows: rawRows
            .map((raw) {
              final row = raw as Map;
              return ComparerTextDiffRow(
                leftLine: row['left'] as int?,
                rightLine: row['right'] as int?,
                kind: row['kind']! as String,
              );
            })
            .toList(growable: false),
        differenceCount: data['differenceCount']! as int,
        leftEncoding: data['leftEncoding']! as String,
        rightEncoding: data['rightEncoding']! as String,
        leftLineEnding: data['leftLineEnding']! as String,
        rightLineEnding: data['rightLineEnding']! as String,
        truncated: data['truncated']! as bool,
        simplified: data['simplified']! as bool,
        tooLarge: data['tooLarge']! as bool,
        limitReason: data['limitReason'] as String?,
      );
    },
  );

  Map<String, Object?> _sourceJson(ComparerSource source) => {
    'kind': source.kind.name,
    'path': source.path,
    'text': source.text,
  };

  @override
  ComparerTask<ComparerBinaryDiffResult> compareBinary(
    String leftPath,
    String rightPath, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'binaryCompare',
    [leftPath, rightPath],
    onProgress: onProgress,
    decode: (value) {
      final data = value! as Map;
      return ComparerBinaryDiffResult(
        leftSize: data['leftSize']! as int,
        rightSize: data['rightSize']! as int,
        firstDifferenceOffset: data['firstDifferenceOffset'] as int?,
        differingBytes: data['differingBytes']! as int,
        differenceRangeCount: data['differenceRangeCount']! as int,
        differenceRanges: (data['differenceRanges']! as List)
            .map((raw) {
              final range = raw as List;
              return ComparerBinaryDiffRange(range[0] as int, range[1] as int);
            })
            .toList(growable: false),
        rangesTruncated: data['rangesTruncated']! as bool,
      );
    },
  );

  @override
  ComparerTask<Uint8List> readBinaryWindow(
    String path,
    int offset,
    int length,
  ) => _runTask(
    'binaryWindow',
    [path, offset, length],
    onProgress: (_) {},
    decode: (value) => value! as Uint8List,
  );

  @override
  ComparerTask<ComparerFolderScanSummary> compareFolders(
    String leftRoot,
    String rightRoot,
    ComparerFolderOptions options, {
    required void Function(List<ComparerFolderEntry> entries) onEntries,
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'folderCompare',
    [leftRoot, rightRoot, options.toJson()],
    onProgress: onProgress,
    onBatch: (batch) => onEntries(
      batch
          .map((entry) => ComparerFolderEntry.fromJson(entry as Map))
          .toList(growable: false),
    ),
    decode: (value) {
      final data = value! as Map;
      return ComparerFolderScanSummary(
        leftSize: data['leftSize']! as int,
        rightSize: data['rightSize']! as int,
        leftModified: data['leftModified'] == null
            ? null
            : DateTime.parse(data['leftModified']! as String),
        rightModified: data['rightModified'] == null
            ? null
            : DateTime.parse(data['rightModified']! as String),
        leftFileCount: data['leftFileCount']! as int,
        rightFileCount: data['rightFileCount']! as int,
        leftFolderCount: data['leftFolderCount']! as int,
        rightFolderCount: data['rightFolderCount']! as int,
        emittedEntryCount: data['emittedEntryCount']! as int,
        truncated: data['truncated']! as bool,
        totalsComplete: data['totalsComplete']! as bool,
      );
    },
  );

  @override
  ComparerTask<Map<String, bool>> compareFolderContent(
    List<ComparerFolderContentPair> pairs, {
    required void Function(ComparerProgress progress) onProgress,
  }) => _runTask(
    'folderContent',
    [pairs.map((pair) => pair.toJson()).toList(growable: false)],
    onProgress: onProgress,
    decode: (value) => (value! as Map).map(
      (key, value) => MapEntry(key as String, value as bool),
    ),
  );

  @override
  ComparerTask<String> saveFolderReport(
    String destinationFolder,
    List<ComparerFolderEntry> entries, {
    required bool csv,
  }) => _runTask(
    'folderReport',
    [
      destinationFolder,
      entries.map((entry) => entry.toJson()).toList(growable: false),
      csv,
    ],
    onProgress: (_) {},
    decode: (value) => value! as String,
  );

  ComparerTask<T> _runTask<T>(
    String operation,
    List<Object?> arguments, {
    required void Function(ComparerProgress progress) onProgress,
    void Function(List<Object?> batch)? onBatch,
    required T Function(Object? value) decode,
  }) {
    final events = ReceivePort();
    final completer = Completer<T>();
    Isolate? isolate;
    var cancelled = false;
    StreamSubscription<Object?>? subscription;

    void finishError(Object error) {
      if (!completer.isCompleted) completer.completeError(error);
      events.close();
      unawaited(subscription?.cancel());
    }

    subscription = events.listen((message) {
      if (message == null) {
        if (!completer.isCompleted) {
          finishError(
            cancelled
                ? const ComparerCancelledException()
                : StateError('Comparer worker exited without a result'),
          );
        }
        return;
      }
      if (message is! Map) return;
      switch (message['type']) {
        case 'progress':
          onProgress(
            ComparerProgress(
              completedBytes: message['completedBytes'] as int? ?? 0,
              totalBytes: message['totalBytes'] as int?,
              completedItems: message['completedItems'] as int?,
              totalItems: message['totalItems'] as int?,
            ),
          );
          break;
        case 'batch':
          final values = message['entries'];
          if (values is List) onBatch?.call(values.cast<Object?>());
          break;
        case 'result':
          if (!completer.isCompleted) {
            try {
              completer.complete(decode(message['value']));
            } catch (error, stackTrace) {
              completer.completeError(error, stackTrace);
            }
          }
          events.close();
          unawaited(subscription?.cancel());
          break;
        case 'error':
          finishError(
            StateError(message['message'] as String? ?? 'Comparer failed'),
          );
          break;
      }
    });

    unawaited(
      Isolate.spawn<Map<String, Object?>>(_runComparerWorker, {
            'sendPort': events.sendPort,
            'operation': operation,
            'arguments': arguments,
          }, onExit: events.sendPort)
          .then((created) {
            isolate = created;
            if (cancelled) created.kill(priority: Isolate.immediate);
          })
          .catchError((Object error, StackTrace stackTrace) {
            finishError(error);
          }),
    );

    return ComparerTask<T>(completer.future, () {
      if (cancelled) return;
      cancelled = true;
      isolate?.kill(priority: Isolate.immediate);
      finishError(const ComparerCancelledException());
    });
  }
}

void _runComparerWorker(Map<String, Object?> message) async {
  final sendPort = message['sendPort']! as SendPort;
  final operation = message['operation']! as String;
  final arguments = message['arguments']! as List;

  void progress({
    int completedBytes = 0,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  }) {
    sendPort.send({
      'type': 'progress',
      'completedBytes': completedBytes,
      'totalBytes': totalBytes,
      'completedItems': completedItems,
      'totalItems': totalItems,
    });
  }

  void emitEntries(List<Map<String, Object?>> entries) {
    sendPort.send({'type': 'batch', 'entries': entries});
  }

  try {
    final result = switch (operation) {
      'inspect' => await _inspectPath(
        arguments[0] as String,
        arguments[1] as String,
        progress,
      ),
      'inspectText' => {'sizeBytes': _utf8Length(arguments[0] as String)},
      'sameFiles' => await _sameFiles(
        arguments[0] as String,
        arguments[1] as String,
        progress,
      ),
      'sameFileText' => await _sameFileText(
        arguments[0] as String,
        arguments[1] as String,
        progress,
      ),
      'hashFile' => await _hashFile(arguments[0] as String, progress),
      'hashText' => _hashText(arguments[0] as String, progress),
      'sameText' => _sameText(
        arguments[0] as String,
        arguments[1] as String,
        progress,
      ),
      'textDiff' => await _textDiff(arguments[0] as Map, progress),
      'binaryCompare' => await _compareBinary(
        arguments[0] as String,
        arguments[1] as String,
        progress,
      ),
      'binaryWindow' => await _readBinaryWindow(
        arguments[0] as String,
        arguments[1] as int,
        arguments[2] as int,
      ),
      'folderCompare' => await _compareFolders(
        arguments[0] as String,
        arguments[1] as String,
        arguments[2] as Map,
        progress,
        emitEntries,
      ),
      'folderContent' => await _compareFolderContent(
        (arguments[0] as List).cast<Map>(),
        progress,
      ),
      'folderReport' => await _saveFolderReport(
        arguments[0] as String,
        (arguments[1] as List).cast<Map>(),
        arguments[2] as bool,
      ),
      _ => throw ArgumentError.value(operation, 'operation'),
    };
    sendPort.send({'type': 'result', 'value': result});
  } catch (error) {
    sendPort.send({'type': 'error', 'message': error.toString()});
  }
}

const _maximumTextBytes = 20 * 1024 * 1024;
const _maximumTextLines = 500000;
const _maximumMyersWork = 2000000;
const _maximumStoredBinaryRanges = 100000;

Future<Map<String, Object?>> _textDiff(
  Map request,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final options = request['options']! as Map;
  final encoding = options['encoding'] as String? ?? 'automatic';
  final firstPartOnly = request['firstPartOnly'] == true;
  final leftSource = request['left']! as Map;
  final rightSource = request['right']! as Map;
  final inputBytes =
      await _sourceByteLength(leftSource) +
      await _sourceByteLength(rightSource);
  if (inputBytes > _maximumTextBytes && !firstPartOnly) {
    return _tooLargeTextResult('Combined text inputs exceed the 20 MB limit.');
  }
  final perSourceByteLimit = firstPartOnly
      ? _maximumTextBytes ~/ 2
      : _maximumTextBytes;
  final left = await _loadText(
    leftSource,
    encoding,
    firstPartOnly,
    perSourceByteLimit,
    _maximumTextLines,
    progress,
  );
  if (left.tooLarge) return _tooLargeTextResult(left.limitReason);
  final right = await _loadText(
    rightSource,
    encoding,
    firstPartOnly,
    perSourceByteLimit,
    math.max(0, _maximumTextLines - left.lines.length),
    progress,
  );
  final tooLarge = left.tooLarge || right.tooLarge;
  if (tooLarge) {
    return _tooLargeTextResult(left.limitReason ?? right.limitReason);
  }
  final leftEntries = _prepareLines(left.lines, options);
  final rightEntries = _prepareLines(right.lines, options);
  final diff = _myersEdits(
    leftEntries.map((line) => line.normalized).toList(growable: false),
    rightEntries.map((line) => line.normalized).toList(growable: false),
    (completed, total) => progress(
      completedBytes: completed,
      completedItems: completed,
      totalItems: total,
    ),
  );
  final rows = _buildDiffRows(diff, leftEntries, rightEntries);
  return {
    'leftLines': left.lines,
    'rightLines': right.lines,
    'rows': [
      for (final row in rows.rows)
        {'left': row.leftLine, 'right': row.rightLine, 'kind': row.kind},
    ],
    'differenceCount': rows.differenceCount,
    'leftEncoding': left.encoding,
    'rightEncoding': right.encoding,
    'leftLineEnding': left.lineEnding,
    'rightLineEnding': right.lineEnding,
    'truncated': left.truncated || right.truncated,
    'simplified': diff.simplified,
    'tooLarge': false,
    'limitReason': null,
  };
}

Future<int> _sourceByteLength(Map source) async {
  if (source['kind'] == ComparerSourceKind.text.name) {
    return _utf8Length(source['text'] as String? ?? '');
  }
  return File(source['path']! as String).length();
}

Map<String, Object?> _tooLargeTextResult(String? reason) => {
  'leftLines': <String>[],
  'rightLines': <String>[],
  'rows': <Object?>[],
  'differenceCount': 0,
  'leftEncoding': 'Unknown',
  'rightEncoding': 'Unknown',
  'leftLineEnding': 'Unknown',
  'rightLineEnding': 'Unknown',
  'truncated': false,
  'simplified': false,
  'tooLarge': true,
  'limitReason': reason ?? 'This input exceeds the text diff limits.',
};

class _LoadedText {
  const _LoadedText({
    required this.lines,
    required this.encoding,
    required this.lineEnding,
    required this.truncated,
    this.tooLarge = false,
    this.limitReason,
  });

  final List<String> lines;
  final String encoding;
  final String lineEnding;
  final bool truncated;
  final bool tooLarge;
  final String? limitReason;
}

Future<_LoadedText> _loadText(
  Map source,
  String override,
  bool firstPartOnly,
  int byteLimit,
  int lineLimit,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final kind = source['kind'] as String?;
  Uint8List bytes;
  var truncated = false;
  if (kind == ComparerSourceKind.text.name) {
    var text = source['text'] as String? ?? '';
    final size = _utf8Length(text);
    if (size > byteLimit && !firstPartOnly) {
      return _LoadedText(
        lines: const [],
        encoding: 'UTF-8',
        lineEnding: 'Unknown',
        truncated: false,
        tooLarge: true,
        limitReason: 'The pasted text exceeds the 20 MB limit.',
      );
    }
    if (size > byteLimit) {
      final end = _textPrefixLength(text, byteLimit);
      text = text.substring(0, end);
      truncated = true;
    }
    return _loadDecodedText(
      text,
      'Unicode',
      truncated,
      firstPartOnly,
      lineLimit,
    );
  } else {
    final path = source['path']! as String;
    final file = File(path);
    final length = await file.length();
    if (length > byteLimit && !firstPartOnly) {
      return _LoadedText(
        lines: const [],
        encoding: 'Unknown',
        lineEnding: 'Unknown',
        truncated: false,
        tooLarge: true,
        limitReason: 'A file exceeds the 20 MB limit.',
      );
    }
    final builder = BytesBuilder(copy: false);
    var read = 0;
    await for (final chunk in file.openRead(0, byteLimit)) {
      builder.add(chunk);
      read += chunk.length;
      progress(completedBytes: read, totalBytes: math.min(length, byteLimit));
    }
    bytes = builder.takeBytes();
    truncated = length > bytes.length;
  }

  final decoded = _decodeText(bytes, override);
  return _loadDecodedText(
    decoded.text,
    decoded.encoding,
    truncated,
    firstPartOnly,
    lineLimit,
  );
}

_LoadedText _loadDecodedText(
  String text,
  String encoding,
  bool truncated,
  bool firstPartOnly,
  int lineLimit,
) {
  final allLines = <String>[];
  final lineBreak = RegExp(r'\r\n|\n|\r');
  var start = 0;
  for (final match in lineBreak.allMatches(text)) {
    allLines.add(text.substring(start, match.start));
    if (allLines.length > lineLimit) break;
    start = match.end;
  }
  final endsInLineBreak = text.endsWith('\n') || text.endsWith('\r');
  if (allLines.length <= lineLimit && (!endsInLineBreak || text.isEmpty)) {
    allLines.add(text.substring(start));
  }
  if (allLines.length > lineLimit && !firstPartOnly) {
    return _LoadedText(
      lines: const [],
      encoding: encoding,
      lineEnding: _lineEnding(text),
      truncated: false,
      tooLarge: true,
      limitReason: 'A file contains more than 500,000 lines.',
    );
  }
  if (allLines.length > lineLimit) {
    allLines.length = lineLimit;
    truncated = true;
  }
  return _LoadedText(
    lines: allLines,
    encoding: encoding,
    lineEnding: _lineEnding(text),
    truncated: truncated,
  );
}

class _DecodedText {
  const _DecodedText(this.text, this.encoding);

  final String text;
  final String encoding;
}

_DecodedText _decodeText(Uint8List bytes, String override) {
  final hasUtf8Bom =
      bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;
  final hasLeBom = bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE;
  final hasBeBom = bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF;
  var encoding = override;
  if (encoding == 'automatic') {
    encoding = hasUtf8Bom
        ? 'utf8'
        : hasLeBom
        ? 'utf16LittleEndian'
        : hasBeBom
        ? 'utf16BigEndian'
        : 'utf8';
    if (!hasUtf8Bom && !hasLeBom && !hasBeBom) {
      try {
        return _DecodedText(utf8.decode(bytes), 'UTF-8');
      } on FormatException {
        encoding = 'windows1252';
      }
    }
  }
  switch (encoding) {
    case 'utf8':
      final start = hasUtf8Bom ? 3 : 0;
      return _DecodedText(
        utf8.decode(bytes.sublist(start), allowMalformed: true),
        'UTF-8',
      );
    case 'utf16LittleEndian':
      return _DecodedText(_decodeUtf16(bytes, littleEndian: true), 'UTF-16 LE');
    case 'utf16BigEndian':
      return _DecodedText(
        _decodeUtf16(bytes, littleEndian: false),
        'UTF-16 BE',
      );
    default:
      return _DecodedText(_decodeWindows1252(bytes), 'Windows-1252');
  }
}

String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
  var start = 0;
  if (bytes.length >= 2 &&
      ((littleEndian && bytes[0] == 0xFF && bytes[1] == 0xFE) ||
          (!littleEndian && bytes[0] == 0xFE && bytes[1] == 0xFF))) {
    start = 2;
  }
  final units = <int>[];
  for (var index = start; index + 1 < bytes.length; index += 2) {
    units.add(
      littleEndian
          ? bytes[index] | (bytes[index + 1] << 8)
          : (bytes[index] << 8) | bytes[index + 1],
    );
  }
  return String.fromCharCodes(units);
}

String _decodeWindows1252(Uint8List bytes) {
  const high = [
    0x20AC,
    0x0081,
    0x201A,
    0x0192,
    0x201E,
    0x2026,
    0x2020,
    0x2021,
    0x02C6,
    0x2030,
    0x0160,
    0x2039,
    0x0152,
    0x008D,
    0x017D,
    0x008F,
    0x0090,
    0x2018,
    0x2019,
    0x201C,
    0x201D,
    0x2022,
    0x2013,
    0x2014,
    0x02DC,
    0x2122,
    0x0161,
    0x203A,
    0x0153,
    0x009D,
    0x017E,
    0x0178,
  ];
  return String.fromCharCodes([
    for (final byte in bytes)
      if (byte >= 0x80 && byte <= 0x9F) high[byte - 0x80] else byte,
  ]);
}

String _lineEnding(String text) {
  final hasCrLf = text.contains('\r\n');
  final withoutCrLf = text.replaceAll('\r\n', '');
  final hasLf = withoutCrLf.contains('\n');
  final hasCr = withoutCrLf.contains('\r');
  if (hasCrLf && (hasLf || hasCr)) return 'Mixed';
  if (hasCrLf) return 'CRLF';
  if (hasLf) return 'LF';
  if (hasCr) return 'CR';
  return 'None';
}

class _LineEntry {
  const _LineEntry(this.originalIndex, this.text, this.normalized);

  final int originalIndex;
  final String text;
  final String normalized;
}

List<_LineEntry> _prepareLines(List<String> lines, Map options) {
  final whitespace = options['whitespaceMode'] as String? ?? 'preserve';
  final ignoreCase = options['ignoreCase'] == true;
  final ignoreBlankLines = options['ignoreBlankLines'] == true;
  final output = <_LineEntry>[];
  for (var index = 0; index < lines.length; index++) {
    final text = lines[index];
    if (ignoreBlankLines && text.trim().isEmpty) continue;
    var normalized = switch (whitespace) {
      'trimEdges' => text.trim(),
      'removeAll' => text.replaceAll(RegExp(r'\s+'), ''),
      _ => text,
    };
    if (ignoreCase) normalized = normalized.toLowerCase();
    output.add(_LineEntry(index, text, normalized));
  }
  return output;
}

class _Edit {
  const _Edit(this.kind, this.leftIndex, this.rightIndex);

  final String kind;
  final int? leftIndex;
  final int? rightIndex;
}

class _MyersResult {
  const _MyersResult(this.edits, this.simplified);

  final List<_Edit> edits;
  final bool simplified;
}

int _traceValue(List<int> layer, int distance, int diagonal) {
  final index = diagonal + distance;
  return index < 0 || index >= layer.length ? -1 : layer[index];
}

_MyersResult _myersEdits(
  List<String> left,
  List<String> right,
  void Function(int completed, int total) onProgress,
) {
  final trace = <List<int>>[];
  var work = 0;
  var traceCells = 0;
  final total = left.length + right.length;
  for (var distance = 0; distance <= total; distance++) {
    final current = List<int>.filled(distance * 2 + 1, -1);
    for (var diagonal = -distance; diagonal <= distance; diagonal += 2) {
      final previous = distance == 0 ? const <int>[] : trace[distance - 1];
      final leftReach = distance == 0
          ? -1
          : _traceValue(previous, distance - 1, diagonal - 1);
      final rightReach = distance == 0
          ? -1
          : _traceValue(previous, distance - 1, diagonal + 1);
      var x = distance == 0
          ? 0
          : diagonal == -distance ||
                (diagonal != distance && leftReach < rightReach)
          ? rightReach
          : leftReach + 1;
      if (x < 0) x = 0;
      var y = x - diagonal;
      while (x < left.length && y < right.length && left[x] == right[y]) {
        x++;
        y++;
        work++;
      }
      current[diagonal + distance] = x;
      work++;
      if (work > _maximumMyersWork ||
          traceCells + current.length > _maximumMyersWork) {
        return _simplifiedEdits(left.length, right.length);
      }
      if (x >= left.length && y >= right.length) {
        trace.add(current);
        traceCells += current.length;
        onProgress(total, total);
        return _backtrackMyers(left, right, trace);
      }
    }
    trace.add(current);
    traceCells += current.length;
    if (distance % 16 == 0) onProgress(distance, math.max(1, total));
  }
  return _simplifiedEdits(left.length, right.length);
}

_MyersResult _backtrackMyers(
  List<String> left,
  List<String> right,
  List<List<int>> trace,
) {
  var x = left.length;
  var y = right.length;
  final reverse = <_Edit>[];
  for (var distance = trace.length - 1; distance > 0; distance--) {
    final previous = trace[distance - 1];
    final diagonal = x - y;
    final leftReach = _traceValue(previous, distance - 1, diagonal - 1);
    final rightReach = _traceValue(previous, distance - 1, diagonal + 1);
    final previousDiagonal =
        diagonal == -distance ||
            (diagonal != distance && leftReach < rightReach)
        ? diagonal + 1
        : diagonal - 1;
    final previousX = _traceValue(previous, distance - 1, previousDiagonal);
    final previousY = previousX - previousDiagonal;
    while (x > previousX && y > previousY) {
      reverse.add(_Edit('equal', x - 1, y - 1));
      x--;
      y--;
    }
    if (x == previousX) {
      reverse.add(_Edit('add', null, y - 1));
      y--;
    } else {
      reverse.add(_Edit('remove', x - 1, null));
      x--;
    }
  }
  while (x > 0 && y > 0) {
    reverse.add(_Edit('equal', x - 1, y - 1));
    x--;
    y--;
  }
  while (x > 0) {
    reverse.add(_Edit('remove', x - 1, null));
    x--;
  }
  while (y > 0) {
    reverse.add(_Edit('add', null, y - 1));
    y--;
  }
  return _MyersResult(reverse.reversed.toList(growable: false), false);
}

_MyersResult _simplifiedEdits(int leftCount, int rightCount) => _MyersResult([
  for (var index = 0; index < leftCount; index++) _Edit('remove', index, null),
  for (var index = 0; index < rightCount; index++) _Edit('add', null, index),
], true);

class _BuiltRows {
  const _BuiltRows(this.rows, this.differenceCount);

  final List<ComparerTextDiffRow> rows;
  final int differenceCount;
}

_BuiltRows _buildDiffRows(
  _MyersResult diff,
  List<_LineEntry> left,
  List<_LineEntry> right,
) {
  final rows = <ComparerTextDiffRow>[];
  var differences = 0;
  for (var cursor = 0; cursor < diff.edits.length;) {
    final edit = diff.edits[cursor];
    if (edit.kind == 'equal') {
      rows.add(
        ComparerTextDiffRow(
          leftLine: left[edit.leftIndex!].originalIndex,
          rightLine: right[edit.rightIndex!].originalIndex,
          kind: 'equal',
        ),
      );
      cursor++;
      continue;
    }
    final removed = <int>[];
    final added = <int>[];
    while (cursor < diff.edits.length && diff.edits[cursor].kind != 'equal') {
      final change = diff.edits[cursor++];
      if (change.leftIndex != null) {
        removed.add(left[change.leftIndex!].originalIndex);
      }
      if (change.rightIndex != null) {
        added.add(right[change.rightIndex!].originalIndex);
      }
    }
    differences++;
    final paired = math.min(removed.length, added.length);
    for (var index = 0; index < paired; index++) {
      rows.add(
        ComparerTextDiffRow(
          leftLine: removed[index],
          rightLine: added[index],
          kind: 'change',
        ),
      );
    }
    for (var index = paired; index < removed.length; index++) {
      rows.add(
        ComparerTextDiffRow(
          leftLine: removed[index],
          rightLine: null,
          kind: 'remove',
        ),
      );
    }
    for (var index = paired; index < added.length; index++) {
      rows.add(
        ComparerTextDiffRow(
          leftLine: null,
          rightLine: added[index],
          kind: 'add',
        ),
      );
    }
  }
  return _BuiltRows(rows, differences);
}

Future<Map<String, Object?>> _compareBinary(
  String leftPath,
  String rightPath,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final leftFile = File(leftPath);
  final rightFile = File(rightPath);
  final leftSize = await leftFile.length();
  final rightSize = await rightFile.length();
  final left = await leftFile.open();
  RandomAccessFile? right;
  final ranges = <List<int>>[];
  var rangeCount = 0;
  var differingBytes = 0;
  int? firstDifference;
  int? openRange;
  var offset = 0;
  try {
    right = await rightFile.open();
    final comparedLength = math.min(leftSize, rightSize);
    while (offset < comparedLength) {
      final count = math.min(64 * 1024, comparedLength - offset);
      final leftChunk = await left.read(count);
      final rightChunk = await right.read(count);
      final actual = math.min(leftChunk.length, rightChunk.length);
      for (var index = 0; index < actual; index++) {
        final position = offset + index;
        if (leftChunk[index] != rightChunk[index]) {
          firstDifference ??= position;
          differingBytes++;
          openRange ??= position;
        } else if (openRange != null) {
          _storeBinaryRange(ranges, openRange, position, () => rangeCount++);
          openRange = null;
        }
      }
      offset += actual;
      progress(
        completedBytes: offset,
        totalBytes: math.max(leftSize, rightSize),
      );
      if (actual == 0) break;
    }
  } finally {
    await left.close();
    await right?.close();
  }
  final commonLength = math.min(leftSize, rightSize);
  final largerLength = math.max(leftSize, rightSize);
  final joinsPrefixRange =
      openRange != null &&
      largerLength > commonLength &&
      offset == commonLength;
  if (openRange != null) {
    _storeBinaryRange(
      ranges,
      openRange,
      joinsPrefixRange ? largerLength : offset,
      () => rangeCount++,
    );
  }
  if (largerLength > commonLength) {
    firstDifference ??= commonLength;
    differingBytes += largerLength - commonLength;
    if (!joinsPrefixRange) {
      _storeBinaryRange(ranges, commonLength, largerLength, () => rangeCount++);
    }
  }
  progress(completedBytes: largerLength, totalBytes: largerLength);
  return {
    'leftSize': leftSize,
    'rightSize': rightSize,
    'firstDifferenceOffset': firstDifference,
    'differingBytes': differingBytes,
    'differenceRangeCount': rangeCount,
    'differenceRanges': ranges,
    'rangesTruncated': rangeCount > ranges.length,
  };
}

void _storeBinaryRange(
  List<List<int>> ranges,
  int start,
  int end,
  void Function() increment,
) {
  if (start >= end) return;
  increment();
  if (ranges.length < _maximumStoredBinaryRanges) {
    ranges.add([start, end]);
  }
}

Future<Uint8List> _readBinaryWindow(String path, int offset, int length) async {
  final file = await File(path).open();
  try {
    await file.setPosition(offset);
    return await file.read(length);
  } finally {
    await file.close();
  }
}

const _maximumFolderRows = comparerFolderRowLimit;
const _maximumFolderDepth = 256;
const _folderResultBatchSize = 256;
const _folderContentChunkSize = 64 * 1024;
const _folderProgressByteInterval = 1024 * 1024;
const _folderTimeTolerance = Duration(seconds: 2);

class _FolderItem {
  _FolderItem({
    required this.relativePath,
    required this.path,
    required this.isDirectory,
    required this.modified,
    required this.size,
  }) : subtreeSize = isDirectory ? 0 : size,
       subtreeFiles = isDirectory ? 0 : 1;

  final String relativePath;
  final String path;
  final bool isDirectory;
  final DateTime modified;
  final int size;
  int subtreeSize;
  int subtreeFiles;
  int subtreeFolders = 0;
  bool ambiguousName = false;
}

class _FolderInventory {
  const _FolderInventory({
    required this.entries,
    required this.size,
    required this.fileCount,
    required this.folderCount,
    required this.truncated,
    required this.totalsComplete,
  });

  final Map<String, _FolderItem> entries;
  final int size;
  final int fileCount;
  final int folderCount;
  final bool truncated;
  final bool totalsComplete;
}

class _FolderTotals {
  const _FolderTotals({
    required this.size,
    required this.fileCount,
    required this.folderCount,
  });

  final int size;
  final int fileCount;
  final int folderCount;
}

Future<Map<String, Object?>> _compareFolders(
  String leftRoot,
  String rightRoot,
  Map options,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
  void Function(List<Map<String, Object?>> entries) emitEntries,
) async {
  final ignoreCase = options['ignoreCase'] == true;
  final patterns = (options['excludePatterns'] as List? ?? const [])
      .whereType<String>()
      .map((pattern) => pattern.trim())
      .where((pattern) => pattern.isNotEmpty)
      .toList(growable: false);
  final includeSubfolders = options['includeSubfolders'] != false;
  final ignoreHidden = options['ignoreHidden'] == true;
  final left = await _scanFolder(
    leftRoot,
    ignoreCase: ignoreCase,
    patterns: patterns,
    includeSubfolders: includeSubfolders,
    ignoreHidden: ignoreHidden,
    progress: progress,
  );
  final right = await _scanFolder(
    rightRoot,
    ignoreCase: ignoreCase,
    patterns: patterns,
    includeSubfolders: includeSubfolders,
    ignoreHidden: ignoreHidden,
    progress: progress,
  );

  final keys = <String>{...left.entries.keys, ...right.entries.keys}.toList()
    ..sort();
  final rows = <ComparerFolderEntry>[];
  final statuses = <String, ComparerFolderStatus>{};
  final canonicalPaths = <String, String>{};
  for (final key in keys.take(_maximumFolderRows)) {
    final leftItem = left.entries[key];
    final rightItem = right.entries[key];
    final itemPath = leftItem?.relativePath ?? rightItem!.relativePath;
    final parentKey = _parentComparisonKey(itemPath, ignoreCase);
    final canonicalParent = parentKey == null
        ? null
        : canonicalPaths[parentKey];
    final relativePath = canonicalParent == null
        ? itemPath
        : '$canonicalParent/${itemPath.split('/').last}';
    canonicalPaths[key] = relativePath;
    final isDirectory =
        leftItem?.isDirectory == true || rightItem?.isDirectory == true;
    final status = _quickFolderStatus(leftItem, rightItem);
    statuses[key] = status;
    rows.add(
      ComparerFolderEntry(
        relativePath: relativePath,
        isDirectory: isDirectory,
        status: status,
        depth: relativePath.split('/').length - 1,
        ambiguous:
            leftItem?.ambiguousName == true ||
            rightItem?.ambiguousName == true,
        leftPath: leftItem?.path,
        rightPath: rightItem?.path,
        leftSize: leftItem == null
            ? null
            : leftItem.isDirectory
            ? leftItem.subtreeSize
            : leftItem.size,
        rightSize: rightItem == null
            ? null
            : rightItem.isDirectory
            ? rightItem.subtreeSize
            : rightItem.size,
        leftModified: leftItem?.modified,
        rightModified: rightItem?.modified,
        leftFileCount: leftItem?.subtreeFiles ?? 0,
        rightFileCount: rightItem?.subtreeFiles ?? 0,
        leftFolderCount: leftItem?.subtreeFolders ?? 0,
        rightFolderCount: rightItem?.subtreeFolders ?? 0,
      ),
    );
  }

  final childrenByParent = <String, List<String>>{};
  for (final row in rows) {
    final parent = _parentComparisonKey(row.relativePath, ignoreCase);
    if (parent == null) continue;
    childrenByParent
        .putIfAbsent(parent, () => <String>[])
        .add(_comparisonKey(row.relativePath, ignoreCase));
  }
  final deepestFirst = rows.toList()
    ..sort((a, b) => b.depth.compareTo(a.depth));
  for (final row in deepestFirst) {
    if (!row.isDirectory ||
        row.ambiguous ||
        row.leftPath == null ||
        row.rightPath == null ||
        _isTypeConflict(row, left.entries, right.entries, ignoreCase)) {
      continue;
    }
    final key = _comparisonKey(row.relativePath, ignoreCase);
    final childStatuses = [
      for (final childKey in childrenByParent[key] ?? const <String>[])
        statuses[childKey]!,
    ];
    if (childStatuses.isNotEmpty) {
      statuses[key] = _combinedFolderStatus(childStatuses);
    }
  }

  for (var index = 0; index < rows.length; index++) {
    rows[index] = rows[index].copyWith(
      status: statuses[_comparisonKey(rows[index].relativePath, ignoreCase)],
    );
    if ((index + 1) % _folderResultBatchSize == 0) {
      emitEntries([
        for (final row
            in rows
                .skip(index + 1 - _folderResultBatchSize)
                .take(_folderResultBatchSize))
          row.toJson(),
      ]);
      progress(completedItems: index + 1, totalItems: rows.length);
    }
  }
  final remainder = rows.length % _folderResultBatchSize;
  if (remainder != 0) {
    emitEntries([
      for (final row in rows.skip(rows.length - remainder)) row.toJson(),
    ]);
  }
  progress(completedItems: rows.length, totalItems: rows.length);

  final leftRootStat = await Directory(leftRoot).stat();
  final rightRootStat = await Directory(rightRoot).stat();
  return {
    'leftSize': left.size,
    'rightSize': right.size,
    'leftModified': leftRootStat.modified.toIso8601String(),
    'rightModified': rightRootStat.modified.toIso8601String(),
    'leftFileCount': left.fileCount,
    'rightFileCount': right.fileCount,
    'leftFolderCount': left.folderCount,
    'rightFolderCount': right.folderCount,
    'emittedEntryCount': rows.length,
    'totalsComplete': left.totalsComplete && right.totalsComplete,
    'truncated': left.truncated || right.truncated || keys.length > rows.length,
  };
}

Future<_FolderInventory> _scanFolder(
  String root, {
  required bool ignoreCase,
  required List<String> patterns,
  required bool includeSubfolders,
  required bool ignoreHidden,
  required void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
}) async {
  final rootDirectory = Directory(root);
  if (!await rootDirectory.exists()) {
    throw FileSystemException('The selected folder no longer exists', root);
  }
  final entries = <String, _FolderItem>{};
  var scanned = 0;
  var scannedBytes = 0;
  var truncated = false;
  var totalsComplete = true;

  Future<_FolderTotals> walk(Directory directory, int depth) async {
    var size = 0;
    var fileCount = 0;
    var folderCount = 0;
    await for (final entity in directory.list(followLinks: false)) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.directory) {
        continue;
      }
      final relativePath = entity.path
          .substring(root.length)
          .replaceAll('\\', '/')
          .replaceFirst(RegExp(r'^/+'), '');
      final name = relativePath.split('/').last;
      if (ignoreHidden && name.startsWith('.')) continue;
      if (_matchesFolderExclude(relativePath, patterns, ignoreCase)) continue;
      final isDirectory = type == FileSystemEntityType.directory;
      final stat = await entity.stat();
      final item = _FolderItem(
        relativePath: relativePath,
        path: entity.path,
        isDirectory: isDirectory,
        modified: stat.modified,
        size: isDirectory ? 0 : stat.size,
      );
      final key = _comparisonKey(relativePath, ignoreCase);
      if (entries.length < _maximumFolderRows) {
        final existing = entries[key];
        if (existing == null) {
          entries[key] = item;
        } else {
          existing.ambiguousName = true;
          truncated = true;
        }
      } else {
        truncated = true;
      }
      scanned++;
      if (isDirectory) {
        if (includeSubfolders) {
          if (depth >= _maximumFolderDepth) {
            truncated = true;
            totalsComplete = false;
          } else {
            final child = await walk(Directory(entity.path), depth + 1);
            item
              ..subtreeSize = child.size
              ..subtreeFiles = child.fileCount
              ..subtreeFolders = child.folderCount;
            size += child.size;
            fileCount += child.fileCount;
            folderCount += child.folderCount + 1;
          }
        }
      } else {
        size += stat.size;
        scannedBytes += stat.size;
        fileCount++;
      }
      if (scanned % _folderResultBatchSize == 0) {
        progress(
          completedBytes: scannedBytes,
          completedItems: scanned,
          totalItems: null,
        );
      }
    }
    return _FolderTotals(
      size: size,
      fileCount: fileCount,
      folderCount: folderCount,
    );
  }

  final totals = await walk(rootDirectory, 0);
  progress(
    completedBytes: scannedBytes,
    completedItems: scanned,
    totalItems: math.max(scanned, 1),
  );
  return _FolderInventory(
    entries: entries,
    size: totals.size,
    fileCount: totals.fileCount,
    folderCount: totals.folderCount,
    truncated: truncated,
    totalsComplete: totalsComplete,
  );
}

ComparerFolderStatus _quickFolderStatus(_FolderItem? left, _FolderItem? right) {
  if (left == null) return ComparerFolderStatus.onlyRight;
  if (right == null) return ComparerFolderStatus.onlyLeft;
  if (left.ambiguousName || right.ambiguousName) {
    return ComparerFolderStatus.different;
  }
  if (left.isDirectory != right.isDirectory) {
    return ComparerFolderStatus.different;
  }
  final leftSize = left.isDirectory ? left.subtreeSize : left.size;
  final rightSize = right.isDirectory ? right.subtreeSize : right.size;
  if (leftSize != rightSize) return ComparerFolderStatus.different;
  final difference = left.modified.difference(right.modified);
  if (difference > _folderTimeTolerance) {
    return ComparerFolderStatus.newerLeft;
  }
  if (difference < -_folderTimeTolerance) {
    return ComparerFolderStatus.newerRight;
  }
  return ComparerFolderStatus.identical;
}

ComparerFolderStatus _combinedFolderStatus(
  List<ComparerFolderStatus> childStatuses,
) {
  if (childStatuses.any(
    (status) =>
        status == ComparerFolderStatus.different ||
        status == ComparerFolderStatus.onlyLeft ||
        status == ComparerFolderStatus.onlyRight,
  )) {
    return ComparerFolderStatus.different;
  }
  final newerLeft = childStatuses.contains(ComparerFolderStatus.newerLeft);
  final newerRight = childStatuses.contains(ComparerFolderStatus.newerRight);
  if (newerLeft && newerRight) return ComparerFolderStatus.different;
  if (newerLeft) return ComparerFolderStatus.newerLeft;
  if (newerRight) return ComparerFolderStatus.newerRight;
  return ComparerFolderStatus.identical;
}

bool _isTypeConflict(
  ComparerFolderEntry row,
  Map<String, _FolderItem> left,
  Map<String, _FolderItem> right,
  bool ignoreCase,
) {
  final key = _comparisonKey(row.relativePath, ignoreCase);
  final leftItem = left[key];
  final rightItem = right[key];
  return leftItem != null &&
      rightItem != null &&
      leftItem.isDirectory != rightItem.isDirectory;
}

bool _matchesFolderExclude(
  String relativePath,
  List<String> patterns,
  bool ignoreCase,
) {
  final name = relativePath.split('/').last;
  final comparedPath = ignoreCase ? relativePath.toLowerCase() : relativePath;
  final comparedName = ignoreCase ? name.toLowerCase() : name;
  for (var pattern in patterns) {
    if (ignoreCase) pattern = pattern.toLowerCase();
    final expression = RegExp(
      '^${RegExp.escape(pattern).replaceAll(r'\*', '.*').replaceAll(r'\?', '.')}\$',
    );
    if (expression.hasMatch(comparedPath) ||
        expression.hasMatch(comparedName)) {
      return true;
    }
  }
  return false;
}

String _comparisonKey(String path, bool ignoreCase) {
  final normalized = path.replaceAll('\\', '/');
  return ignoreCase ? normalized.toLowerCase() : normalized;
}

String? _parentRelativePath(String path) {
  final separator = path.lastIndexOf('/');
  return separator < 0 ? null : path.substring(0, separator);
}

String? _parentComparisonKey(String path, bool ignoreCase) {
  final parent = _parentRelativePath(path);
  return parent == null ? null : _comparisonKey(parent, ignoreCase);
}

Future<Map<String, bool>> _compareFolderContent(
  List<Map> rawPairs,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final pairs = rawPairs
      .map(
        (pair) => (
          relativePath: pair['relativePath']! as String,
          leftPath: pair['leftPath']! as String,
          rightPath: pair['rightPath']! as String,
          size: pair['size']! as int,
        ),
      )
      .toList(growable: false);
  final totalBytes = pairs.fold<int>(0, (total, pair) => total + pair.size * 2);
  final results = <String, bool>{};
  var completedBytes = 0;
  var lastReportedBytes = 0;
  for (var pairIndex = 0; pairIndex < pairs.length; pairIndex++) {
    final pair = pairs[pairIndex];
    final leftFile = File(pair.leftPath);
    final rightFile = File(pair.rightPath);
    final leftLength = await leftFile.length();
    final rightLength = await rightFile.length();
    var identical = leftLength == rightLength && leftLength == pair.size;
    var pairCompletedBytes = 0;
    if (identical) {
      final left = await leftFile.open();
      final right = await rightFile.open();
      try {
        while (true) {
          final leftChunk = await left.read(_folderContentChunkSize);
          final rightChunk = await right.read(_folderContentChunkSize);
          pairCompletedBytes +=
              math.max(leftChunk.length, rightChunk.length) * 2;
          completedBytes += math.max(leftChunk.length, rightChunk.length) * 2;
          if (leftChunk.length != rightChunk.length) {
            identical = false;
            break;
          }
          if (leftChunk.isEmpty) break;
          for (var index = 0; index < leftChunk.length; index++) {
            if (leftChunk[index] != rightChunk[index]) {
              identical = false;
              break;
            }
          }
          if (completedBytes - lastReportedBytes >=
              _folderProgressByteInterval) {
            progress(
              completedBytes: completedBytes,
              totalBytes: totalBytes,
              completedItems: pairIndex,
              totalItems: pairs.length,
            );
            lastReportedBytes = completedBytes;
          }
          if (!identical) break;
        }
      } finally {
        await left.close();
        await right.close();
      }
    }
    completedBytes += math.max(pair.size * 2 - pairCompletedBytes, 0);
    results[pair.relativePath] = identical;
    if ((pairIndex + 1) % 64 == 0 || pairIndex + 1 == pairs.length) {
      progress(
        completedBytes: completedBytes,
        totalBytes: totalBytes,
        completedItems: pairIndex + 1,
        totalItems: pairs.length,
      );
      lastReportedBytes = completedBytes;
    }
  }
  progress(
    completedBytes: totalBytes,
    totalBytes: totalBytes,
    completedItems: pairs.length,
    totalItems: pairs.length,
  );
  return results;
}

Future<String> _saveFolderReport(
  String destinationFolder,
  List<Map> rawEntries,
  bool csv,
) async {
  final directory = Directory(destinationFolder);
  if (!await directory.exists()) {
    throw FileSystemException(
      'The selected report folder no longer exists',
      destinationFolder,
    );
  }
  final now = DateTime.now();
  final stamp =
      '${now.year.toString().padLeft(4, '0')}'
      '${now.month.toString().padLeft(2, '0')}'
      '${now.day.toString().padLeft(2, '0')}-'
      '${now.hour.toString().padLeft(2, '0')}'
      '${now.minute.toString().padLeft(2, '0')}'
      '${now.second.toString().padLeft(2, '0')}';
  final extension = csv ? 'csv' : 'txt';
  var file = File(
    '${directory.path}${Platform.pathSeparator}comparer-report-$stamp.$extension',
  );
  var suffix = 1;
  while (await file.exists()) {
    file = File(
      '${directory.path}${Platform.pathSeparator}'
      'comparer-report-$stamp-$suffix.$extension',
    );
    suffix++;
  }
  final sink = file.openWrite();
  try {
    if (csv) {
      sink.writeln(
        'status,relative path,left size,right size,left modified,right modified',
      );
    } else {
      sink.writeln('Comparer differences');
      sink.writeln(
        'Status | Relative path | Left size | Right size | Left modified | Right modified',
      );
    }
    for (final raw in rawEntries) {
      if (raw['status'] == ComparerFolderStatus.identical.name) continue;
      final row = ComparerFolderEntry.fromJson(raw);
      final fields = [
        _folderStatusLabel(row.status),
        row.relativePath,
        row.leftSize?.toString() ?? '',
        row.rightSize?.toString() ?? '',
        row.leftModified?.toIso8601String() ?? '',
        row.rightModified?.toIso8601String() ?? '',
      ];
      sink.writeln(csv ? fields.map(_csvField).join(',') : fields.join(' | '));
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
  return file.path;
}

String _csvField(String value) => '"${value.replaceAll('"', '""')}"';

String _folderStatusLabel(ComparerFolderStatus status) => switch (status) {
  ComparerFolderStatus.identical => 'Identical',
  ComparerFolderStatus.different => 'Different',
  ComparerFolderStatus.onlyLeft => 'Only on the left',
  ComparerFolderStatus.onlyRight => 'Only on the right',
  ComparerFolderStatus.newerLeft => 'Newer on the left',
  ComparerFolderStatus.newerRight => 'Newer on the right',
};

Future<Map<String, Object?>> _inspectPath(
  String path,
  String kind,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw FileSystemException('The selected path no longer exists', path);
  }
  final name = _basename(path);
  final extension = _extension(name);
  final isHidden = name.startsWith('.');
  final stat = await FileStat.stat(path);
  if (kind == ComparerSourceKind.file.name) {
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('The selected file is unavailable', path);
    }
    final sample = await File(path)
        .openRead(0, 4096)
        .fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
    final content = _contentInfo(sample);
    return {
      'name': name,
      'path': path,
      'extension': extension,
      'detectedType': content['detectedType'],
      'contentKind': content['contentKind'],
      'encoding': content['encoding'],
      'sizeBytes': stat.size,
      'modified': stat.modified.toIso8601String(),
      'isHidden': isHidden,
    };
  }

  if (type != FileSystemEntityType.directory) {
    throw FileSystemException('The selected folder is unavailable', path);
  }
  final pending = <String>[path];
  var fileCount = 0;
  var folderCount = 0;
  var totalBytes = 0;
  var completedItems = 0;
  progress(completedItems: 0, totalItems: 1);
  while (pending.isNotEmpty) {
    final current = pending.removeLast();
    await for (final entity in Directory(current).list(followLinks: false)) {
      final entityType = await FileSystemEntity.type(
        entity.path,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.directory) {
        folderCount++;
        pending.add(entity.path);
      } else if (entityType == FileSystemEntityType.file) {
        fileCount++;
        totalBytes += await File(entity.path).length();
      }
      completedItems++;
      if (completedItems % 32 == 0) {
        progress(
          completedBytes: totalBytes,
          completedItems: completedItems,
          totalItems: completedItems + pending.length,
        );
      }
    }
  }
  progress(
    completedBytes: totalBytes,
    completedItems: completedItems,
    totalItems: math.max(1, completedItems),
  );
  return {
    'name': name,
    'path': path,
    'extension': extension,
    'detectedType': 'Folder',
    'sizeBytes': totalBytes,
    'modified': stat.modified.toIso8601String(),
    'isHidden': isHidden,
    'fileCount': fileCount,
    'folderCount': folderCount,
  };
}

Future<bool> _sameFiles(
  String leftPath,
  String rightPath,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final left = File(leftPath);
  final right = File(rightPath);
  final leftLength = await left.length();
  final rightLength = await right.length();
  if (leftLength != rightLength) {
    progress(completedBytes: 0, totalBytes: math.max(leftLength, rightLength));
    return false;
  }
  final leftHandle = await left.open();
  final rightHandle = await right.open();
  try {
    var completed = 0;
    while (true) {
      final leftChunk = await leftHandle.read(64 * 1024);
      final rightChunk = await rightHandle.read(64 * 1024);
      if (leftChunk.length != rightChunk.length) return false;
      if (leftChunk.isEmpty) break;
      for (var index = 0; index < leftChunk.length; index++) {
        if (leftChunk[index] != rightChunk[index]) return false;
      }
      completed += leftChunk.length;
      progress(completedBytes: completed, totalBytes: leftLength);
    }
    return true;
  } finally {
    await leftHandle.close();
    await rightHandle.close();
  }
}

Future<bool> _sameFileText(
  String path,
  String text,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final file = File(path);
  final totalBytes = _utf8Length(text);
  if (await file.length() != totalBytes) {
    progress(completedBytes: 0, totalBytes: totalBytes);
    return false;
  }
  final handle = await file.open();
  try {
    var textOffset = 0;
    var completed = 0;
    while (textOffset < text.length) {
      var end = math.min(textOffset + 8192, text.length);
      if (end < text.length &&
          text.codeUnitAt(end - 1) >= 0xD800 &&
          text.codeUnitAt(end - 1) <= 0xDBFF &&
          text.codeUnitAt(end) >= 0xDC00 &&
          text.codeUnitAt(end) <= 0xDFFF) {
        end--;
      }
      final expected = utf8.encode(text.substring(textOffset, end));
      final actual = await _readUpTo(handle, expected.length);
      if (actual.length != expected.length) return false;
      for (var index = 0; index < expected.length; index++) {
        if (expected[index] != actual[index]) return false;
      }
      textOffset = end;
      completed += expected.length;
      progress(completedBytes: completed, totalBytes: totalBytes);
    }
    return true;
  } finally {
    await handle.close();
  }
}

Future<Uint8List> _readUpTo(RandomAccessFile handle, int count) async {
  final builder = BytesBuilder(copy: false);
  var remaining = count;
  while (remaining > 0) {
    final chunk = await handle.read(remaining);
    if (chunk.isEmpty) break;
    builder.add(chunk);
    remaining -= chunk.length;
  }
  return builder.takeBytes();
}

Future<String> _hashFile(
  String path,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) async {
  final file = File(path);
  final totalBytes = await file.length();
  final digestSink = _FinalDigestSink();
  final converter = sha256.startChunkedConversion(digestSink);
  var completedBytes = 0;
  await for (final chunk in file.openRead()) {
    converter.add(chunk);
    completedBytes += chunk.length;
    progress(completedBytes: completedBytes, totalBytes: totalBytes);
  }
  converter.close();
  return digestSink.digest!.toString();
}

String _hashText(
  String text,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) {
  final digestSink = _FinalDigestSink();
  final converter = sha256.startChunkedConversion(digestSink);
  const chunkSize = 8192;
  final totalBytes = _utf8Length(text);
  var completedBytes = 0;
  for (var offset = 0; offset < text.length;) {
    var end = math.min(offset + chunkSize, text.length);
    if (end < text.length &&
        text.codeUnitAt(end - 1) >= 0xD800 &&
        text.codeUnitAt(end - 1) <= 0xDBFF &&
        text.codeUnitAt(end) >= 0xDC00 &&
        text.codeUnitAt(end) <= 0xDFFF) {
      end--;
    }
    final bytes = utf8.encode(text.substring(offset, end));
    converter.add(bytes);
    completedBytes += bytes.length;
    progress(completedBytes: completedBytes, totalBytes: totalBytes);
    offset = end;
  }
  converter.close();
  return digestSink.digest!.toString();
}

bool _sameText(
  String left,
  String right,
  void Function({
    int completedBytes,
    int? totalBytes,
    int? completedItems,
    int? totalItems,
  })
  progress,
) {
  if (left.length != right.length) return false;
  const chunkSize = 8192;
  final totalBytes = _utf8Length(left);
  var completedBytes = 0;
  for (var offset = 0; offset < left.length;) {
    var end = math.min(offset + chunkSize, left.length);
    if (end < left.length &&
        left.codeUnitAt(end - 1) >= 0xD800 &&
        left.codeUnitAt(end - 1) <= 0xDBFF &&
        left.codeUnitAt(end) >= 0xDC00 &&
        left.codeUnitAt(end) <= 0xDFFF) {
      end--;
    }
    for (var index = offset; index < end; index++) {
      if (left.codeUnitAt(index) != right.codeUnitAt(index)) return false;
    }
    completedBytes += _utf8LengthRange(left, offset, end);
    progress(completedBytes: completedBytes, totalBytes: totalBytes);
    offset = end;
  }
  return true;
}

class _FinalDigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest value) => digest = value;

  @override
  void close() {}
}

int _utf8Length(String value) => _utf8LengthRange(value, 0, value.length);

int _textPrefixLength(String text, int byteLimit) {
  var index = 0;
  var bytes = 0;
  while (index < text.length) {
    final unit = text.codeUnitAt(index);
    final isPair =
        unit >= 0xD800 &&
        unit <= 0xDBFF &&
        index + 1 < text.length &&
        text.codeUnitAt(index + 1) >= 0xDC00 &&
        text.codeUnitAt(index + 1) <= 0xDFFF;
    final increment = isPair
        ? 4
        : unit <= 0x7F
        ? 1
        : unit <= 0x7FF
        ? 2
        : 3;
    if (bytes + increment > byteLimit) break;
    bytes += increment;
    index += isPair ? 2 : 1;
  }
  return index;
}

int _utf8LengthRange(String value, int start, int end) {
  var bytes = 0;
  for (var index = start; index < end; index++) {
    final unit = value.codeUnitAt(index);
    if (unit <= 0x7F) {
      bytes++;
    } else if (unit <= 0x7FF) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        index + 1 < end &&
        value.codeUnitAt(index + 1) >= 0xDC00 &&
        value.codeUnitAt(index + 1) <= 0xDFFF) {
      bytes += 4;
      index++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

String _basename(String path) =>
    path
        .replaceAll('\\', '/')
        .split('/')
        .where((part) => part.isNotEmpty)
        .lastOrNull ??
    path;

String _extension(String name) {
  final dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot).toLowerCase();
}

Map<String, String> _contentInfo(List<int> sample) {
  bool starts(List<int> signature) {
    if (sample.length < signature.length) return false;
    for (var index = 0; index < signature.length; index++) {
      if (sample[index] != signature[index]) return false;
    }
    return true;
  }

  Map<String, String> result(
    String type,
    ComparerContentKind kind, [
    String? encoding,
  ]) {
    final result = {'detectedType': type, 'contentKind': kind.name};
    if (encoding != null) result['encoding'] = encoding;
    return result;
  }

  if (starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return result('PNG image', ComparerContentKind.image);
  }
  if (starts([0xFF, 0xD8, 0xFF])) {
    return result('JPEG image', ComparerContentKind.image);
  }
  if (starts([0x47, 0x49, 0x46, 0x38])) {
    return result('GIF image', ComparerContentKind.image);
  }
  if (starts([0x42, 0x4D])) {
    return result('BMP image', ComparerContentKind.image);
  }
  final prefix = String.fromCharCodes(
    sample.take(4096),
  ).replaceFirst('\uFEFF', '').trimLeft().toLowerCase();
  if (prefix.startsWith('<svg') ||
      (prefix.startsWith('<?xml') && prefix.contains('<svg'))) {
    return result('SVG image', ComparerContentKind.image);
  }
  if (starts([0x52, 0x49, 0x46, 0x46]) &&
      sample.length >= 12 &&
      String.fromCharCodes(sample.sublist(8, 12)) == 'WEBP') {
    return result('WebP image', ComparerContentKind.image);
  }
  if (sample.length >= 8 &&
      String.fromCharCodes(sample.sublist(4, 8)) == 'ftyp') {
    return result('Video', ComparerContentKind.video);
  }
  if (starts([0x52, 0x49, 0x46, 0x46]) &&
      sample.length >= 12 &&
      String.fromCharCodes(sample.sublist(8, 12)) == 'AVI ') {
    return result('AVI video', ComparerContentKind.video);
  }
  if (starts([0x1A, 0x45, 0xDF, 0xA3])) {
    return result('Matroska video', ComparerContentKind.video);
  }
  if (starts([0x49, 0x44, 0x33])) {
    return result('MP3 audio', ComparerContentKind.audio);
  }
  if (starts([0x4F, 0x67, 0x67, 0x53])) {
    return result('Ogg audio', ComparerContentKind.audio);
  }
  if (starts([0x66, 0x4C, 0x61, 0x43])) {
    return result('FLAC audio', ComparerContentKind.audio);
  }
  if (starts([0x52, 0x49, 0x46, 0x46]) &&
      sample.length >= 12 &&
      String.fromCharCodes(sample.sublist(8, 12)) == 'WAVE') {
    return result('WAVE audio', ComparerContentKind.audio);
  }
  if (sample.length >= 2 && sample[0] == 0xFF && (sample[1] & 0xE0) == 0xE0) {
    return result('MPEG audio', ComparerContentKind.audio);
  }
  if (starts([0x25, 0x50, 0x44, 0x46])) {
    return result('PDF document', ComparerContentKind.binary);
  }
  if (starts([0x50, 0x4B, 0x03, 0x04])) {
    return result('ZIP archive', ComparerContentKind.binary);
  }
  if (starts([0xEF, 0xBB, 0xBF])) {
    return result('Text', ComparerContentKind.text, 'UTF-8');
  }
  if (starts([0xFF, 0xFE])) {
    return result('Text', ComparerContentKind.text, 'UTF-16 LE');
  }
  if (starts([0xFE, 0xFF])) {
    return result('Text', ComparerContentKind.text, 'UTF-16 BE');
  }
  final hasControl = sample.any(
    (byte) => byte < 32 && byte != 9 && byte != 10 && byte != 13,
  );
  try {
    utf8.decode(sample, allowMalformed: false);
    if (!hasControl) {
      return result('Text', ComparerContentKind.text, 'UTF-8');
    }
  } on FormatException {
    // Invalid UTF-8 is checked as Windows-1252 below.
  }
  final hasNull = sample.contains(0);
  final controlCount = sample
      .where((byte) => byte < 32 && byte != 9 && byte != 10 && byte != 13)
      .length;
  final isLikelyText =
      !hasNull && (sample.isEmpty || controlCount / sample.length < 0.01);
  return isLikelyText
      ? result('Text', ComparerContentKind.text, 'Windows-1252')
      : result('Binary data', ComparerContentKind.binary);
}
