import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../domain/entities/comparer_diff.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/repositories/comparer_repository.dart';
import '../common/built_in_viewer_shell.dart';

class ComparerBinaryDiffView extends StatefulWidget {
  const ComparerBinaryDiffView({
    super.key,
    required this.repository,
    required this.leftPath,
    required this.rightPath,
    required this.leftName,
    required this.rightName,
    required this.leftSize,
    required this.rightSize,
    required this.sideBySide,
  });

  final ComparerRepository repository;
  final String leftPath;
  final String rightPath;
  final String leftName;
  final String rightName;
  final int leftSize;
  final int rightSize;
  final bool sideBySide;

  @override
  State<ComparerBinaryDiffView> createState() => _ComparerBinaryDiffViewState();
}

class _ComparerBinaryDiffViewState extends State<ComparerBinaryDiffView> {
  static const _pageSize = 64 * 1024;
  static const _bytesPerRow = 16;
  static const _estimatedRowHeight = 62.0;
  final ScrollController _scrollController = ScrollController();
  final Map<int, _BinaryPage> _pages = {};
  final Set<int> _loadingPages = {};
  final Map<int, List<ComparerTask<Uint8List>>> _windowTasks = {};
  ComparerTask<ComparerBinaryDiffResult>? _compareTask;
  ComparerBinaryDiffResult? _result;
  ComparerProgress? _progress;
  Object? _error;
  bool _comparing = false;
  bool _chromeHidden = false;
  int _currentRange = -1;

  @override
  void initState() {
    super.initState();
    unawaited(_compare());
  }

  @override
  void didUpdateWidget(covariant ComparerBinaryDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.leftPath != widget.leftPath ||
        oldWidget.rightPath != widget.rightPath) {
      _pages.clear();
      unawaited(_compare());
    }
  }

  @override
  void dispose() {
    _compareTask?.cancel();
    for (final tasks in _windowTasks.values) {
      for (final task in tasks) {
        task.cancel();
      }
    }
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _compare() async {
    _compareTask?.cancel();
    setState(() {
      _comparing = true;
      _result = null;
      _error = null;
      _progress = null;
    });
    final task = widget.repository.compareBinary(
      widget.leftPath,
      widget.rightPath,
      onProgress: (progress) {
        if (mounted) setState(() => _progress = progress);
      },
    );
    _compareTask = task;
    try {
      final result = await task.result;
      if (!mounted || !identical(task, _compareTask)) return;
      setState(() {
        _result = result;
        _comparing = false;
      });
    } on ComparerCancelledException {
      if (mounted && identical(task, _compareTask)) {
        setState(() => _comparing = false);
      }
    } catch (error) {
      if (mounted && identical(task, _compareTask)) {
        setState(() {
          _comparing = false;
          _error = error;
        });
      }
    }
  }

  void _ensurePage(int start) {
    if (_pages.containsKey(start) ||
        _loadingPages.contains(start) ||
        _loadingPages.length >= 2) {
      return;
    }
    final leftSize = _result?.leftSize ?? widget.leftSize;
    final rightSize = _result?.rightSize ?? widget.rightSize;
    if (start >= math.max(leftSize, rightSize)) {
      return;
    }
    _loadingPages.add(start);
    final leftLength = math.max(0, math.min(_pageSize, leftSize - start));
    final rightLength = math.max(0, math.min(_pageSize, rightSize - start));
    final tasks = <ComparerTask<Uint8List>>[];
    _windowTasks[start] = tasks;
    if (leftLength > 0) {
      tasks.add(
        widget.repository.readBinaryWindow(widget.leftPath, start, leftLength),
      );
    }
    if (rightLength > 0) {
      tasks.add(
        widget.repository.readBinaryWindow(
          widget.rightPath,
          start,
          rightLength,
        ),
      );
    }
    unawaited(() async {
      try {
        var index = 0;
        final left = leftLength == 0
            ? Uint8List(0)
            : await tasks[index++].result;
        final right = rightLength == 0
            ? Uint8List(0)
            : await tasks[index].result;
        if (!mounted) return;
        setState(() {
          _pages[start] = _BinaryPage(left, right);
          while (_pages.length > 5) {
            _pages.remove(_pages.keys.first);
          }
        });
      } catch (error) {
        for (final task in tasks) {
          task.cancel();
        }
        if (mounted) setState(() => _error = error);
      } finally {
        _loadingPages.remove(start);
        _windowTasks.remove(start);
      }
    }());
  }

  void _goToRange(int direction) {
    final ranges = _result?.differenceRanges ?? const [];
    if (ranges.isEmpty) return;
    final next = _currentRange < 0
        ? (direction > 0 ? 0 : ranges.length - 1)
        : (_currentRange + direction).clamp(0, ranges.length - 1);
    setState(() => _currentRange = next);
    _goToOffset(ranges[next].start);
  }

  void _goToOffset(int offset) {
    final result = _result;
    if (result == null) return;
    final maxOffset = math.max(result.leftSize, result.rightSize);
    final bounded = offset.clamp(0, math.max(0, maxOffset - 1));
    final pageStart = (bounded ~/ _pageSize) * _pageSize;
    _ensurePage(pageStart);
    if (_scrollController.hasClients) {
      unawaited(
        _scrollController.animateTo(
          (bounded ~/ _bytesPerRow * _estimatedRowHeight).clamp(
            0,
            _scrollController.position.maxScrollExtent,
          ),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  Future<void> _showOffsetDialog() async {
    final controller = TextEditingController();
    try {
      final value = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Go to offset'),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.text,
            decoration: const InputDecoration(
              hintText: 'Decimal or 0x-prefixed hexadecimal',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final value = controller.text.trim();
                final offset = value.toLowerCase().startsWith('0x')
                    ? int.tryParse(value.substring(2), radix: 16)
                    : int.tryParse(value);
                if (offset != null && offset >= 0) {
                  Navigator.pop(context, offset);
                }
              },
              child: const Text('Go'),
            ),
          ],
        ),
      );
      if (value != null) _goToOffset(value);
    } finally {
      controller.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final completedResult = _result;
    final result =
        completedResult ??
        ComparerBinaryDiffResult(
          leftSize: widget.leftSize,
          rightSize: widget.rightSize,
          firstDifferenceOffset: null,
          differingBytes: 0,
          differenceRangeCount: 0,
          differenceRanges: const [],
          rangesTruncated: false,
        );
    final maxSize = math.max(result.leftSize, result.rightSize);
    final rowCount = (maxSize + _bytesPerRow - 1) ~/ _bytesPerRow;
    final activeRange = _currentRange < 0
        ? result.firstDifferenceOffset
        : _currentRange < result.differenceRanges.length
        ? result.differenceRanges[_currentRange].start
        : null;
    return BuiltInViewerShell(
      name:
          'Left · ${widget.leftName} · ${widget.leftPath} ↔ '
          'Right · ${widget.rightName} · ${widget.rightPath}',
      isChromeHidden: _chromeHidden,
      onChromeHiddenChanged: (hidden) => setState(() => _chromeHidden = hidden),
      showOpenWithAnother: false,
      onOpenWithAnother: () {},
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Left · ${widget.leftName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
                Expanded(
                  child: Text(
                    'Right · ${widget.rightName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
              ],
            ),
          ),
          if (_comparing) _progressStatus(),
          if (_error != null)
            Row(
              children: [
                Expanded(child: Text('Could not compare: $_error')),
                TextButton(
                  onPressed: () => unawaited(_compare()),
                  child: const Text('Retry'),
                ),
              ],
            ),
          if (completedResult != null) ...[
            _summary(result),
            Row(
              children: [
                IconButton(
                  tooltip: 'Previous difference',
                  onPressed: result.differenceRanges.isEmpty
                      ? null
                      : () => _goToRange(-1),
                  icon: const Icon(Icons.keyboard_arrow_up),
                ),
                Expanded(
                  child: Text(
                    result.differenceRangeCount == 0
                        ? '0 differences'
                        : '${_currentRange < 0 ? 0 : _currentRange + 1} / ${result.differenceRangeCount} ranges',
                  ),
                ),
                IconButton(
                  tooltip: 'Next difference',
                  onPressed: result.differenceRanges.isEmpty
                      ? null
                      : () => _goToRange(1),
                  icon: const Icon(Icons.keyboard_arrow_down),
                ),
                TextButton.icon(
                  onPressed: _showOffsetDialog,
                  icon: const Icon(Icons.pin_drop_outlined),
                  label: const Text('Go to offset'),
                ),
              ],
            ),
          ] else if (!_comparing)
            TextButton.icon(
              onPressed: () => unawaited(_compare()),
              icon: const Icon(Icons.refresh),
              label: const Text('Scan for differences'),
            ),
          if (result.rangesTruncated)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                'Only the first ${result.differenceRanges.length} ranges are retained for navigation.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          Expanded(
            child: ListView.builder(
              controller: _scrollController,
              itemCount: rowCount,
              itemBuilder: (context, index) {
                final offset = index * _bytesPerRow;
                final pageStart = (offset ~/ _pageSize) * _pageSize;
                _ensurePage(pageStart);
                final page = _pages[pageStart];
                return _binaryRow(
                  result: result,
                  page: page,
                  pageStart: pageStart,
                  offset: offset,
                  activeRange: activeRange,
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _progressStatus() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _progress == null
                    ? 'Scanning in background; hex view is available.'
                    : '${_formatBytes(_progress!.completedBytes)} of ${_formatBytes(_progress!.totalBytes ?? 0)} compared',
              ),
              LinearProgressIndicator(value: _progress?.fraction),
            ],
          ),
        ),
        IconButton(
          tooltip: 'Cancel compare',
          onPressed: () {
            _compareTask?.cancel();
            setState(() => _comparing = false);
          },
          icon: const Icon(Icons.close),
        ),
      ],
    ),
  );

  Widget _summary(ComparerBinaryDiffResult result) {
    final sizeDifference = result.leftSize - result.rightSize;
    final commonLength = math.min(result.leftSize, result.rightSize);
    final isPrefix =
        sizeDifference != 0 && result.firstDifferenceOffset == commonLength;
    final sizeText = sizeDifference == 0
        ? 'Same size'
        : '${_formatBytes(sizeDifference.abs())} ${sizeDifference > 0 ? 'larger on Left' : 'larger on Right'}';
    final first = result.firstDifferenceOffset == null
        ? 'No differing bytes'
        : 'First difference: 0x${result.firstDifferenceOffset!.toRadixString(16).toUpperCase()} (${result.firstDifferenceOffset} bytes)';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            Text(result.differingBytes == 0 ? 'Identical' : first),
            Text('${result.differingBytes} differing bytes'),
            Text('${result.differenceRangeCount} ranges'),
            Text(sizeText),
            if (isPrefix)
              Text(
                'Shorter file ends at 0x${commonLength.toRadixString(16).toUpperCase()}',
              ),
          ],
        ),
      ),
    );
  }

  Widget _binaryRow({
    required ComparerBinaryDiffResult result,
    required _BinaryPage? page,
    required int pageStart,
    required int offset,
    required int? activeRange,
  }) {
    if (page == null) {
      return SizedBox(
        height: widget.sideBySide
            ? _estimatedRowHeight
            : _estimatedRowHeight * 2,
        child: Center(
          child: Text(
            'Reading offset 0x${offset.toRadixString(16).toUpperCase()}…',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      );
    }
    final leftRelative = offset - pageStart;
    final left = _bytesAt(page.left, leftRelative, _bytesPerRow);
    final right = _bytesAt(page.right, leftRelative, _bytesPerRow);
    return Container(
      color:
          activeRange != null &&
              offset <= activeRange &&
              activeRange < offset + _bytesPerRow
          ? Theme.of(context).colorScheme.secondaryContainer
          : null,
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 4),
      child: widget.sideBySide
          ? Row(
              children: [
                Expanded(
                  child: _hexLine(left, offset, isLeft: true, result: result),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _hexLine(right, offset, isLeft: false, result: result),
                ),
              ],
            )
          : Column(
              children: [
                _hexLine(left, offset, isLeft: true, result: result),
                _hexLine(right, offset, isLeft: false, result: result),
              ],
            ),
    );
  }

  List<int> _bytesAt(Uint8List? bytes, int start, int count) {
    if (bytes == null || start >= bytes.length) return const [];
    final end = math.min(bytes.length, start + count);
    return bytes.sublist(start, end);
  }

  Widget _hexLine(
    List<int> bytes,
    int offset, {
    required bool isLeft,
    required ComparerBinaryDiffResult result,
  }) {
    final fileSize = isLeft ? result.leftSize : result.rightSize;
    final hex = <TextSpan>[];
    final ascii = <TextSpan>[];
    for (var index = 0; index < _bytesPerRow; index++) {
      final position = offset + index;
      final present = index < bytes.length && position < fileSize;
      final value = present ? bytes[index] : null;
      final differs = _isDifferent(result.differenceRanges, position);
      final style = differs
          ? TextStyle(
              color: Theme.of(context).colorScheme.onErrorContainer,
              backgroundColor: Theme.of(context).colorScheme.errorContainer,
              fontWeight: FontWeight.bold,
            )
          : null;
      hex.add(
        TextSpan(
          text: present
              ? '${value!.toRadixString(16).padLeft(2, '0')} '
              : '-- ',
          style: style,
        ),
      );
      final character = value == null
          ? ' '
          : value >= 0x20 && value <= 0x7E
          ? String.fromCharCode(value)
          : '.';
      ascii.add(TextSpan(text: character, style: style));
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: 560,
          child: Row(
            children: [
              SizedBox(
                width: 24,
                child: Text(
                  isLeft ? 'L' : 'R',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
              SizedBox(
                width: 76,
                child: Text(
                  offset.toRadixString(16).padLeft(8, '0'),
                  style: _monoStyle(context),
                ),
              ),
              SizedBox(
                width: 384,
                child: Text.rich(
                  TextSpan(style: _monoStyle(context), children: hex),
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                ),
              ),
              SizedBox(
                width: 72,
                child: Text.rich(
                  TextSpan(style: _monoStyle(context), children: ascii),
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  TextStyle _monoStyle(BuildContext context) =>
      Theme.of(context).textTheme.bodySmall!.copyWith(fontFamily: 'monospace');

  bool _isDifferent(List<ComparerBinaryDiffRange> ranges, int offset) {
    var low = 0;
    var high = ranges.length - 1;
    while (low <= high) {
      final middle = (low + high) ~/ 2;
      final range = ranges[middle];
      if (offset < range.start) {
        high = middle - 1;
      } else if (offset >= range.end) {
        low = middle + 1;
      } else {
        return true;
      }
    }
    return false;
  }
}

class _BinaryPage {
  const _BinaryPage(this.left, this.right);

  final Uint8List left;
  final Uint8List right;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var index = -1;
  do {
    value /= 1024;
    index++;
  } while (value >= 1024 && index < units.length - 1);
  return '${value.toStringAsFixed(1)} ${units[index]}';
}
