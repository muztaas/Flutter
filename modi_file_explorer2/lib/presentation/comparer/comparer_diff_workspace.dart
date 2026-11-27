import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../domain/entities/comparer_diff.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/repositories/comparer_repository.dart';
import '../image_viewer/image_file_preview.dart';
import 'binary_diff_view.dart';
import 'text_diff_view.dart';

enum _ComparerDiffMode { text, binary }

class ComparerDiffWorkspace extends StatefulWidget {
  const ComparerDiffWorkspace({
    super.key,
    required this.repository,
    required this.left,
    required this.right,
    required this.leftOverview,
    required this.rightOverview,
    required this.sideBySide,
    required this.onToggleLayout,
    this.leftMediaInfo,
    this.rightMediaInfo,
  });

  final ComparerRepository repository;
  final ComparerSource left;
  final ComparerSource right;
  final ComparerItemOverview leftOverview;
  final ComparerItemOverview rightOverview;
  final bool sideBySide;
  final VoidCallback onToggleLayout;
  final String? leftMediaInfo;
  final String? rightMediaInfo;

  @override
  State<ComparerDiffWorkspace> createState() => _ComparerDiffWorkspaceState();
}

class _ComparerDiffWorkspaceState extends State<ComparerDiffWorkspace> {
  late _ComparerDiffMode _mode = _initialMode;

  _ComparerDiffMode get _initialMode {
    if (widget.left.kind == ComparerSourceKind.text ||
        widget.right.kind == ComparerSourceKind.text) {
      return _ComparerDiffMode.text;
    }
    return widget.leftOverview.contentKind == ComparerContentKind.text &&
            widget.rightOverview.contentKind == ComparerContentKind.text
        ? _ComparerDiffMode.text
        : _ComparerDiffMode.binary;
  }

  bool get _hasFilePair =>
      widget.left.kind == ComparerSourceKind.file &&
      widget.right.kind == ComparerSourceKind.file;

  bool get _hasMedia =>
      widget.leftOverview.contentKind == ComparerContentKind.image ||
      widget.leftOverview.contentKind == ComparerContentKind.video ||
      widget.leftOverview.contentKind == ComparerContentKind.audio ||
      widget.rightOverview.contentKind == ComparerContentKind.image ||
      widget.rightOverview.contentKind == ComparerContentKind.video ||
      widget.rightOverview.contentKind == ComparerContentKind.audio;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final workspaceHeight = math.max(380.0, size.height * 0.62);
    return SizedBox(
      height: workspaceHeight,
      child: Column(
        children: [
          if (_hasMedia) _mediaPreview(),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Compare as',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
                IconButton(
                  tooltip: widget.sideBySide
                      ? 'Stack panes'
                      : 'Show side by side',
                  onPressed: widget.onToggleLayout,
                  icon: Icon(
                    widget.sideBySide ? Icons.view_agenda : Icons.view_column,
                  ),
                ),
                SegmentedButton<_ComparerDiffMode>(
                  segments: const [
                    ButtonSegment(
                      value: _ComparerDiffMode.text,
                      icon: Icon(Icons.notes),
                      label: Text('Text'),
                    ),
                    ButtonSegment(
                      value: _ComparerDiffMode.binary,
                      icon: Icon(Icons.memory),
                      label: Text('Binary'),
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (selection) =>
                      setState(() => _mode = selection.first),
                ),
              ],
            ),
          ),
          Expanded(
            child: _mode == _ComparerDiffMode.text
                ? ComparerTextDiffView(
                    key: ValueKey(
                      'text-${widget.left.displayPath}-${widget.right.displayPath}',
                    ),
                    repository: widget.repository,
                    left: widget.left,
                    right: widget.right,
                    sideBySide: widget.sideBySide,
                    onSwitchToBinary: () =>
                        setState(() => _mode = _ComparerDiffMode.binary),
                  )
                : !_hasFilePair
                ? const Center(
                    child: Text('Binary comparison requires two files.'),
                  )
                : ComparerBinaryDiffView(
                    key: ValueKey(
                      'binary-${widget.left.path}-${widget.right.path}',
                    ),
                    repository: widget.repository,
                    leftPath: widget.left.path!,
                    rightPath: widget.right.path!,
                    leftName: widget.left.name,
                    rightName: widget.right.name,
                    leftSize: widget.leftOverview.sizeBytes,
                    rightSize: widget.rightOverview.sizeBytes,
                    sideBySide: widget.sideBySide,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _mediaPreview() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          children: [
            Text(
              'Media preview',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            if (widget.sideBySide)
              Row(
                children: [
                  Expanded(child: _mediaSide(true)),
                  const VerticalDivider(width: 1),
                  Expanded(child: _mediaSide(false)),
                ],
              )
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: _mediaSide(true)),
                  const SizedBox(width: 8),
                  Expanded(child: _mediaSide(false)),
                ],
              ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _hasFilePair
                    ? () => setState(() => _mode = _ComparerDiffMode.binary)
                    : null,
                icon: const Icon(Icons.memory),
                label: const Text('Compare as binary'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mediaSide(bool leftSide) {
    final source = leftSide ? widget.left : widget.right;
    final overview = leftSide ? widget.leftOverview : widget.rightOverview;
    final mediaInfo = leftSide ? widget.leftMediaInfo : widget.rightMediaInfo;
    final isImage = overview.contentKind == ComparerContentKind.image;
    final canPreviewImage =
        isImage &&
        overview.sizeBytes <= 8 * 1024 * 1024 &&
        source.kind == ComparerSourceKind.file;
    final background = Theme.of(context).colorScheme.surfaceContainerLow;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${leftSide ? 'Left' : 'Right'} · ${source.name}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: 96,
          width: double.infinity,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(8),
            ),
            child: canPreviewImage
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: ImageFilePreview(
                      path: source.path!,
                      fit: BoxFit.contain,
                      decodeWidth: 320,
                      loadingBuilder: (_) => const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      errorBuilder: (_, _, _) => const Center(
                        child: Icon(Icons.broken_image_outlined),
                      ),
                    ),
                  )
                : Center(
                    child: Icon(
                      overview.contentKind == ComparerContentKind.video
                          ? Icons.movie_outlined
                          : overview.contentKind == ComparerContentKind.audio
                          ? Icons.audiotrack
                          : Icons.image_outlined,
                      size: 38,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
          ),
        ),
        Text(
          '${overview.detectedType} · ${_formatBytes(overview.sizeBytes)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (mediaInfo != null)
          Text(
            mediaInfo,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (isImage && !canPreviewImage)
          Text(
            'Preview omitted for files over 8 MB.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    );
  }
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
