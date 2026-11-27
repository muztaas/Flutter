import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/tabs/tabs_manager.dart';
import '../../domain/entities/comparer_diff.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/repositories/comparer_repository.dart';
import '../common/built_in_viewer_shell.dart';

class ComparerTextDiffView extends StatefulWidget {
  const ComparerTextDiffView({
    super.key,
    required this.repository,
    required this.left,
    required this.right,
    required this.sideBySide,
    required this.onSwitchToBinary,
  });

  final ComparerRepository repository;
  final ComparerSource left;
  final ComparerSource right;
  final bool sideBySide;
  final VoidCallback onSwitchToBinary;

  @override
  State<ComparerTextDiffView> createState() => _ComparerTextDiffViewState();
}

class _ComparerTextDiffViewState extends State<ComparerTextDiffView> {
  static const _estimatedRowHeight = 38.0;
  final ScrollController _leftScroll = ScrollController();
  final ScrollController _rightScroll = ScrollController();
  ComparerTextOptions _options = const ComparerTextOptions();
  ComparerTask<ComparerTextDiffResult>? _task;
  ComparerTextDiffResult? _result;
  ComparerProgress? _progress;
  Object? _error;
  bool _loading = false;
  bool _syncing = false;
  bool _leftChromeHidden = false;
  bool _rightChromeHidden = false;
  int _differenceCursor = -1;
  List<int> _differenceRows = const [];

  @override
  void initState() {
    super.initState();
    _leftScroll.addListener(_syncLeftToRight);
    _rightScroll.addListener(_syncRightToLeft);
    unawaited(_runDiff());
  }

  @override
  void didUpdateWidget(covariant ComparerTextDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.left != widget.left || oldWidget.right != widget.right) {
      unawaited(_runDiff());
    }
  }

  @override
  void dispose() {
    _task?.cancel();
    _leftScroll
      ..removeListener(_syncLeftToRight)
      ..dispose();
    _rightScroll
      ..removeListener(_syncRightToLeft)
      ..dispose();
    super.dispose();
  }

  void _syncLeftToRight() => _syncScroll(_leftScroll, _rightScroll);

  void _syncRightToLeft() => _syncScroll(_rightScroll, _leftScroll);

  void _syncScroll(ScrollController source, ScrollController target) {
    if (!_options.synchronize ||
        _syncing ||
        !source.hasClients ||
        !target.hasClients) {
      return;
    }
    _syncing = true;
    target.jumpTo(source.offset.clamp(0, target.position.maxScrollExtent));
    _syncing = false;
  }

  Future<void> _runDiff({bool firstPartOnly = false}) async {
    _task?.cancel();
    setState(() {
      _loading = true;
      _result = null;
      _error = null;
      _progress = null;
      _differenceCursor = -1;
    });
    final task = widget.repository.compareText(
      widget.left,
      widget.right,
      _options,
      firstPartOnly: firstPartOnly,
      onProgress: (progress) {
        if (mounted) setState(() => _progress = progress);
      },
    );
    _task = task;
    try {
      final result = await task.result;
      if (!mounted || !identical(task, _task)) return;
      setState(() {
        _result = result;
        _loading = false;
        _differenceRows = [
          for (var index = 0; index < result.rows.length; index++)
            if (result.rows[index].isDifferent) index,
          if (!_options.ignoreLineEndings &&
              result.leftLineEnding != result.rightLineEnding)
            result.rows.length,
        ];
      });
    } on ComparerCancelledException {
      if (mounted && identical(task, _task)) {
        setState(() => _loading = false);
      }
    } catch (error) {
      if (mounted && identical(task, _task)) {
        setState(() {
          _loading = false;
          _error = error;
        });
      }
    }
  }

  void _setOptions(ComparerTextOptions options) {
    setState(() => _options = options);
    unawaited(_runDiff());
  }

  int get _differenceCount {
    final result = _result;
    if (result == null) return 0;
    final lineEndingDifference =
        !_options.ignoreLineEndings &&
        result.leftLineEnding != result.rightLineEnding;
    return result.differenceCount + (lineEndingDifference ? 1 : 0);
  }

  void _moveDifference(int direction) {
    if (_differenceRows.isEmpty) return;
    final next = _differenceCursor < 0
        ? (direction > 0 ? 0 : _differenceRows.length - 1)
        : (_differenceCursor + direction).clamp(0, _differenceRows.length - 1);
    setState(() => _differenceCursor = next);
    _scrollToRow(_differenceRows[next]);
  }

  void _scrollToRow(int row) {
    final position = row * _estimatedRowHeight;
    void move(ScrollController controller) {
      if (!controller.hasClients) return;
      unawaited(
        controller.animateTo(
          position.clamp(0, controller.position.maxScrollExtent),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        ),
      );
    }

    move(_leftScroll);
    if (!_options.unified) move(_rightScroll);
  }

  void _jumpFromStrip(TapDownDetails details, double height) {
    final result = _result;
    if (result == null || result.rows.isEmpty) return;
    final row = ((details.localPosition.dy / height) * result.rows.length)
        .floor()
        .clamp(0, result.rows.length - 1);
    _scrollToRow(row);
    final index = _differenceRows.indexOf(row);
    if (index >= 0) setState(() => _differenceCursor = index);
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    if (_loading) {
      return _loadingView();
    }
    if (_error != null) {
      return Center(child: Text('Could not compare text: $_error'));
    }
    if (result == null) {
      return Center(
        child: TextButton.icon(
          onPressed: () => unawaited(_runDiff()),
          icon: const Icon(Icons.refresh),
          label: const Text('Run text comparison'),
        ),
      );
    }
    if (result.tooLarge) return _limitView(result.limitReason);

    final endingsDiffer = result.leftLineEnding != result.rightLineEnding;
    return Column(
      children: [
        _optionsPanel(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Detected encoding: ${result.leftEncoding} / ${result.rightEncoding}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _differenceCount == 0
                      ? 'Identical'
                      : '$_differenceCount difference${_differenceCount == 1 ? '' : 's'}',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              IconButton(
                tooltip: 'Previous difference',
                onPressed: _differenceRows.isEmpty
                    ? null
                    : () => _moveDifference(-1),
                icon: const Icon(Icons.keyboard_arrow_up),
              ),
              Text(
                _differenceRows.isEmpty
                    ? '0 / 0'
                    : '${_differenceCursor < 0 ? 0 : _differenceCursor + 1} / ${_differenceRows.length}',
              ),
              IconButton(
                tooltip: 'Next difference',
                onPressed: _differenceRows.isEmpty
                    ? null
                    : () => _moveDifference(1),
                icon: const Icon(Icons.keyboard_arrow_down),
              ),
            ],
          ),
        ),
        if (endingsDiffer)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Line endings differ: ${result.leftLineEnding} vs ${result.rightLineEnding}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
        if (result.truncated || result.simplified)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Text(
              [
                if (result.truncated)
                  'Showing only the first part of the input.',
                if (result.simplified)
                  'A complex change region was grouped to keep memory bounded.',
              ].join(' '),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                right: 12,
                child: _options.unified
                    ? _unifiedView(result)
                    : _pairedView(result),
              ),
              Positioned(
                top: 0,
                bottom: 0,
                right: 0,
                width: 10,
                child: Builder(
                  builder: (stripContext) => GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (details) {
                      final box = stripContext.findRenderObject()! as RenderBox;
                      _jumpFromStrip(details, box.size.height);
                    },
                    child: CustomPaint(
                      painter: _DifferenceStripPainter(
                        rows: result.rows,
                        color: Theme.of(context).colorScheme.error,
                        background: Theme.of(
                          context,
                        ).colorScheme.surfaceContainerHighest,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _loadingView() => Column(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      const CircularProgressIndicator(),
      const SizedBox(height: 8),
      Text(
        _progress == null
            ? 'Reading and comparing lines...'
            : '${_progress!.completedItems ?? 0} of ${_progress!.totalItems ?? 0} diff steps',
      ),
      TextButton.icon(
        onPressed: () {
          _task?.cancel();
          setState(() => _loading = false);
        },
        icon: const Icon(Icons.close),
        label: const Text('Cancel'),
      ),
    ],
  );

  Widget _limitView(String? reason) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(reason ?? 'This input exceeds the text diff limits.'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: () => unawaited(_runDiff(firstPartOnly: true)),
                child: const Text('Compare first part'),
              ),
              OutlinedButton(
                onPressed: widget.onSwitchToBinary,
                child: const Text('Switch to Binary compare'),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _optionsPanel() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        DropdownButton<ComparerWhitespaceMode>(
          value: _options.whitespaceMode,
          items: const [
            DropdownMenuItem(
              value: ComparerWhitespaceMode.preserve,
              child: Text('Whitespace: exact'),
            ),
            DropdownMenuItem(
              value: ComparerWhitespaceMode.trimEdges,
              child: Text('Ignore leading/trailing'),
            ),
            DropdownMenuItem(
              value: ComparerWhitespaceMode.removeAll,
              child: Text('Ignore all whitespace'),
            ),
          ],
          onChanged: (value) {
            if (value != null) {
              _setOptions(_options.copyWith(whitespaceMode: value));
            }
          },
        ),
        FilterChip(
          label: const Text('Ignore case'),
          selected: _options.ignoreCase,
          onSelected: (value) =>
              _setOptions(_options.copyWith(ignoreCase: value)),
        ),
        FilterChip(
          label: const Text('Ignore blank'),
          selected: _options.ignoreBlankLines,
          onSelected: (value) =>
              _setOptions(_options.copyWith(ignoreBlankLines: value)),
        ),
        FilterChip(
          label: const Text('Ignore line endings'),
          selected: _options.ignoreLineEndings,
          onSelected: (value) =>
              _setOptions(_options.copyWith(ignoreLineEndings: value)),
        ),
        FilterChip(
          label: const Text('Wrap'),
          selected: _options.wrapLines,
          onSelected: (value) =>
              setState(() => _options = _options.copyWith(wrapLines: value)),
        ),
        FilterChip(
          label: const Text('Unified'),
          selected: _options.unified,
          onSelected: (value) {
            setState(() => _options = _options.copyWith(unified: value));
            _jumpToBeginning();
          },
        ),
        FilterChip(
          label: const Text('Sync scroll'),
          selected: _options.synchronize,
          onSelected: (value) =>
              setState(() => _options = _options.copyWith(synchronize: value)),
        ),
        DropdownButton<int>(
          value: _options.tabWidth,
          items: const [
            DropdownMenuItem(value: 2, child: Text('Tabs: 2')),
            DropdownMenuItem(value: 4, child: Text('Tabs: 4')),
            DropdownMenuItem(value: 8, child: Text('Tabs: 8')),
          ],
          onChanged: (value) {
            if (value != null) {
              setState(() => _options = _options.copyWith(tabWidth: value));
            }
          },
        ),
        DropdownButton<ComparerTextEncoding>(
          value: _options.encoding,
          items: const [
            DropdownMenuItem(
              value: ComparerTextEncoding.automatic,
              child: Text('Encoding: Auto'),
            ),
            DropdownMenuItem(
              value: ComparerTextEncoding.utf8,
              child: Text('UTF-8'),
            ),
            DropdownMenuItem(
              value: ComparerTextEncoding.utf16LittleEndian,
              child: Text('UTF-16 LE'),
            ),
            DropdownMenuItem(
              value: ComparerTextEncoding.utf16BigEndian,
              child: Text('UTF-16 BE'),
            ),
            DropdownMenuItem(
              value: ComparerTextEncoding.windows1252,
              child: Text('Windows-1252'),
            ),
          ],
          onChanged: (value) {
            if (value != null) {
              _setOptions(_options.copyWith(encoding: value));
            }
          },
        ),
      ],
    ),
  );

  void _jumpToBeginning() {
    if (_leftScroll.hasClients) _leftScroll.jumpTo(0);
    if (_rightScroll.hasClients) _rightScroll.jumpTo(0);
  }

  Widget _pairedView(ComparerTextDiffResult result) {
    final left = _pane(result: result, leftSide: true, controller: _leftScroll);
    final right = _pane(
      result: result,
      leftSide: false,
      controller: _rightScroll,
    );
    if (widget.sideBySide) {
      return Row(
        children: [
          Expanded(child: left),
          const VerticalDivider(width: 1),
          Expanded(child: right),
        ],
      );
    }
    return Column(
      children: [
        Expanded(child: left),
        const Divider(height: 1),
        Expanded(child: right),
      ],
    );
  }

  Widget _pane({
    required ComparerTextDiffResult result,
    required bool leftSide,
    required ScrollController controller,
  }) {
    final source = leftSide ? widget.left : widget.right;
    final title = leftSide ? 'Left' : 'Right';
    return BuiltInViewerShell(
      name: '$title · ${source.name} · ${source.displayPath}',
      isChromeHidden: leftSide ? _leftChromeHidden : _rightChromeHidden,
      onChromeHiddenChanged: (hidden) => setState(() {
        if (leftSide) {
          _leftChromeHidden = hidden;
        } else {
          _rightChromeHidden = hidden;
        }
      }),
      showOpenWithAnother: false,
      onOpenWithAnother: () {},
      actions: [
        if (source.kind == ComparerSourceKind.file)
          IconButton(
            tooltip: 'Open in Text Editor',
            onPressed: () => TabsManager.instance.openTextEditor(source.path!),
            icon: const Icon(Icons.edit_outlined),
          ),
      ],
      child: Scrollbar(
        controller: controller,
        child: ListView.builder(
          controller: controller,
          itemCount: result.rows.length,
          itemBuilder: (context, index) {
            final row = result.rows[index];
            final lineIndex = leftSide ? row.leftLine : row.rightLine;
            final lines = leftSide ? result.leftLines : result.rightLines;
            final peerIndex = leftSide ? row.rightLine : row.leftLine;
            final peerLines = leftSide ? result.rightLines : result.leftLines;
            final text = lineIndex == null ? null : lines[lineIndex];
            final peer = peerIndex == null ? null : peerLines[peerIndex];
            return _lineCell(
              text: text,
              peer: peer,
              lineNumber: lineIndex == null ? null : lineIndex + 1,
              kind: row.kind,
              leftSide: leftSide,
            );
          },
        ),
      ),
    );
  }

  Widget _lineCell({
    required String? text,
    required String? peer,
    required int? lineNumber,
    required String kind,
    required bool leftSide,
  }) {
    final colors = Theme.of(context).colorScheme;
    final background = switch (kind) {
      'add' => colors.tertiaryContainer,
      'remove' => colors.errorContainer,
      'change' => colors.primaryContainer,
      _ => colors.surface,
    };
    final displayed = text?.replaceAll('\t', ' ' * _options.tabWidth);
    final spans = text == null
        ? const <TextSpan>[]
        : _wordDiffSpans(
            displayed!,
            peer?.replaceAll('\t', ' ' * _options.tabWidth),
            leftSide: leftSide,
            ignoreCase: _options.ignoreCase,
            changedColor: kind == 'remove'
                ? colors.onErrorContainer.withValues(alpha: 0.2)
                : colors.onTertiaryContainer.withValues(alpha: 0.25),
          );
    return Container(
      constraints: const BoxConstraints(minHeight: 34),
      color: background,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 42,
            child: Text(
              lineNumber?.toString() ?? '',
              textAlign: TextAlign.right,
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: text == null
                ? const SizedBox(height: 20)
                : SelectableText.rich(
                    TextSpan(
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
                      children: spans,
                    ),
                    maxLines: _options.wrapLines ? null : 1,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _unifiedView(ComparerTextDiffResult result) {
    final lines = <_UnifiedLine>[];
    for (final row in result.rows) {
      if (row.kind == 'equal') {
        lines.add(
          _UnifiedLine(' ', result.leftLines[row.leftLine!], row.leftLine!),
        );
      } else {
        if (row.leftLine != null) {
          lines.add(
            _UnifiedLine('-', result.leftLines[row.leftLine!], row.leftLine!),
          );
        }
        if (row.rightLine != null) {
          lines.add(
            _UnifiedLine(
              '+',
              result.rightLines[row.rightLine!],
              row.rightLine!,
            ),
          );
        }
      }
    }
    return ListView.builder(
      controller: _leftScroll,
      itemCount: lines.length,
      itemBuilder: (context, index) {
        final line = lines[index];
        final color = line.prefix == '-'
            ? Theme.of(context).colorScheme.errorContainer
            : line.prefix == '+'
            ? Theme.of(context).colorScheme.tertiaryContainer
            : Theme.of(context).colorScheme.surface;
        return Container(
          color: color,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(
            children: [
              SizedBox(
                width: 42,
                child: Text(
                  '${line.lineNumber + 1}',
                  textAlign: TextAlign.right,
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ),
              const SizedBox(width: 8),
              Text(line.prefix, style: Theme.of(context).textTheme.labelMedium),
              const SizedBox(width: 6),
              Expanded(
                child: SelectableText(
                  line.text.replaceAll('\t', ' ' * _options.tabWidth),
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
                  maxLines: _options.wrapLines ? null : 1,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _UnifiedLine {
  const _UnifiedLine(this.prefix, this.text, this.lineNumber);

  final String prefix;
  final String text;
  final int lineNumber;
}

List<TextSpan> _wordDiffSpans(
  String text,
  String? peer, {
  required bool leftSide,
  required bool ignoreCase,
  required Color changedColor,
}) {
  if (peer == null) return [TextSpan(text: text)];
  final thisTokens = _wordTokens(text);
  final peerTokens = _wordTokens(peer);
  if (thisTokens.length * peerTokens.length > 4000) {
    return [
      TextSpan(
        text: text,
        style: TextStyle(backgroundColor: changedColor),
      ),
    ];
  }
  final rows = thisTokens.length + 1;
  final columns = peerTokens.length + 1;
  final lcs = List.generate(rows, (_) => List<int>.filled(columns, 0));
  String normalize(String token) => ignoreCase ? token.toLowerCase() : token;
  for (var i = thisTokens.length - 1; i >= 0; i--) {
    for (var j = peerTokens.length - 1; j >= 0; j--) {
      lcs[i][j] = normalize(thisTokens[i]) == normalize(peerTokens[j])
          ? lcs[i + 1][j + 1] + 1
          : math.max(lcs[i + 1][j], lcs[i][j + 1]);
    }
  }
  final matched = <int>{};
  var i = 0;
  var j = 0;
  while (i < thisTokens.length && j < peerTokens.length) {
    if (normalize(thisTokens[i]) == normalize(peerTokens[j])) {
      matched.add(i++);
      j++;
    } else if (lcs[i + 1][j] >= lcs[i][j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  final style = TextStyle(backgroundColor: changedColor);
  return [
    for (var index = 0; index < thisTokens.length; index++)
      TextSpan(
        text: thisTokens[index],
        style: matched.contains(index) ? null : style,
      ),
  ];
}

List<String> _wordTokens(String text) => RegExp(
  r'\s+|[A-Za-z0-9_]+|[^\sA-Za-z0-9_]',
).allMatches(text).map((match) => match.group(0)!).toList(growable: false);

class _DifferenceStripPainter extends CustomPainter {
  const _DifferenceStripPainter({
    required this.rows,
    required this.color,
    required this.background,
  });

  final List<ComparerTextDiffRow> rows;
  final Color color;
  final Color background;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
    if (rows.isEmpty) return;
    final paint = Paint()..color = color;
    for (var index = 0; index < rows.length; index++) {
      if (rows[index].isDifferent) {
        final y = (index / rows.length) * size.height;
        canvas.drawRect(Rect.fromLTWH(1, y, size.width - 2, 2), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DifferenceStripPainter oldDelegate) =>
      oldDelegate.rows != rows ||
      oldDelegate.color != color ||
      oldDelegate.background != background;
}
