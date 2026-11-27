import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/tabs/tabs_manager.dart';
import '../../domain/entities/comparer_folder.dart';
import '../../domain/entities/comparer_source.dart';
import '../../domain/repositories/comparer_repository.dart';

class ComparerFolderDiffView extends ConsumerStatefulWidget {
  const ComparerFolderDiffView({
    super.key,
    required this.repository,
    required this.left,
    required this.right,
    required this.onOverviews,
    required this.chooseReportFolder,
  });

  final ComparerRepository repository;
  final ComparerSource left;
  final ComparerSource right;
  final void Function(ComparerItemOverview left, ComparerItemOverview right)
  onOverviews;
  final Future<String?> Function() chooseReportFolder;

  @override
  ConsumerState<ComparerFolderDiffView> createState() =>
      _ComparerFolderDiffViewState();
}

class _ComparerFolderDiffViewState
    extends ConsumerState<ComparerFolderDiffView> {
  final _searchController = TextEditingController();
  final _excludeController = TextEditingController(text: '*.tmp');
  final Set<String> _expandedFolders = {};
  final Set<String> _selectedRows = {};
  ComparerFolderOptions _options = const ComparerFolderOptions();
  ComparerFolderMode _mode = ComparerFolderMode.quick;
  ComparerFolderFilter _filter = ComparerFolderFilter.all;
  List<ComparerFolderEntry> _quickEntries = const [];
  List<ComparerFolderEntry> _entries = const [];
  ComparerFolderScanSummary? _summary;
  ComparerTask<ComparerFolderScanSummary>? _scanTask;
  ComparerTask<Map<String, bool>>? _contentTask;
  ComparerTask<String>? _reportTask;
  ComparerProgress? _progress;
  Object? _error;
  bool _scanning = false;
  bool _scanCancelled = false;
  bool _comparingContent = false;
  bool _savingReport = false;
  int _scanRunId = 0;
  int _contentRunId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  @override
  void didUpdateWidget(covariant ComparerFolderDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.left.path != widget.left.path ||
        oldWidget.right.path != widget.right.path) {
      unawaited(_scan());
    }
  }

  @override
  void dispose() {
    _scanRunId++;
    _contentRunId++;
    _scanTask?.cancel();
    _contentTask?.cancel();
    _reportTask?.cancel();
    _searchController.dispose();
    _excludeController.dispose();
    super.dispose();
  }

  void _message(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _scan() async {
    final runId = ++_scanRunId;
    _contentRunId++;
    _scanTask?.cancel();
    _contentTask?.cancel();
    setState(() {
      _scanning = true;
      _scanCancelled = false;
      _comparingContent = false;
      _error = null;
      _progress = null;
      _quickEntries = const [];
      _entries = const [];
      _summary = null;
      _selectedRows.clear();
      _expandedFolders.clear();
    });
    final collected = <ComparerFolderEntry>[];
    final task = widget.repository.compareFolders(
      widget.left.path!,
      widget.right.path!,
      _options,
      onEntries: (batch) {
        if (!mounted || runId != _scanRunId) return;
        collected.addAll(batch);
        setState(() {
          _quickEntries = collected;
          _entries = _quickEntries;
        });
      },
      onProgress: (progress) {
        if (mounted && runId == _scanRunId) {
          setState(() => _progress = progress);
        }
      },
    );
    _scanTask = task;
    try {
      final summary = await task.result;
      if (!mounted || runId != _scanRunId) return;
      setState(() {
        _summary = summary;
        _quickEntries = List.unmodifiable(_quickEntries);
        _entries = _quickEntries;
      });
      widget.onOverviews(
        _folderOverview(
          widget.left.path!,
          summary.leftSize,
          summary.leftModified,
          summary.leftFileCount,
          summary.leftFolderCount,
          summary.totalsComplete,
        ),
        _folderOverview(
          widget.right.path!,
          summary.rightSize,
          summary.rightModified,
          summary.rightFileCount,
          summary.rightFolderCount,
          summary.totalsComplete,
        ),
      );
    } on ComparerCancelledException {
      if (mounted && runId == _scanRunId) {
        setState(() => _scanCancelled = true);
      }
    } catch (error) {
      if (mounted && runId == _scanRunId) setState(() => _error = error);
    } finally {
      if (mounted && runId == _scanRunId) setState(() => _scanning = false);
    }
  }

  ComparerItemOverview _folderOverview(
    String path,
    int size,
    DateTime? modified,
    int files,
    int folders,
    bool totalsComplete,
  ) {
    final normalized = path
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final name = normalized.split('/').lastOrNull ?? path;
    return ComparerItemOverview(
      name: name,
      path: path,
      extension: '',
      detectedType: totalsComplete ? 'Folder' : 'Folder (partial scan)',
      sizeBytes: size,
      modified: modified,
      isHidden: name.startsWith('.'),
      fileCount: files,
      folderCount: folders,
    );
  }

  Future<void> _changeOptions(ComparerFolderOptions options) async {
    setState(() {
      _options = options;
      _mode = ComparerFolderMode.quick;
    });
    await _scan();
  }

  Future<void> _setMode(ComparerFolderMode mode) async {
    if (mode == _mode) return;
    setState(() {
      _mode = mode;
      _entries = _quickEntries;
    });
    if (mode == ComparerFolderMode.content) {
      await _runContent();
    }
  }

  List<ComparerFolderContentPair> _contentPairs({bool selectedOnly = false}) {
    final selected = _selectedRows.toList(growable: false);
    bool isSelectedOrChild(String relativePath) {
      if (!selectedOnly || selected.isEmpty) return true;
      final candidate = _options.ignoreCase
          ? relativePath.toLowerCase()
          : relativePath;
      for (final selectedPath in selected) {
        final parent = _options.ignoreCase
            ? selectedPath.toLowerCase()
            : selectedPath;
        if (candidate == parent || candidate.startsWith('$parent/')) {
          return true;
        }
      }
      return false;
    }

    return [
      for (final entry in _quickEntries)
        if (!entry.isDirectory &&
            !entry.ambiguous &&
            entry.leftPath != null &&
            entry.rightPath != null &&
            entry.leftSize != null &&
            entry.leftSize == entry.rightSize &&
            isSelectedOrChild(entry.relativePath))
          ComparerFolderContentPair(
            relativePath: entry.relativePath,
            leftPath: entry.leftPath!,
            rightPath: entry.rightPath!,
            size: entry.leftSize!,
          ),
    ];
  }

  Future<void> _runContent({bool selectedOnly = false}) async {
    if (_scanning || _quickEntries.isEmpty) return;
    _contentTask?.cancel();
    final pairs = _contentPairs(selectedOnly: selectedOnly);
    if (pairs.isEmpty) {
      _message(
        selectedOnly
            ? 'The selection has no same-size file pairs to compare.'
            : 'There are no same-size file pairs to compare.',
      );
      return;
    }
    final runId = ++_contentRunId;
    setState(() {
      _mode = ComparerFolderMode.content;
      _comparingContent = true;
      _progress = null;
      _entries = _quickEntries;
      _error = null;
    });
    final task = widget.repository.compareFolderContent(
      pairs,
      onProgress: (progress) {
        if (mounted && runId == _contentRunId) {
          setState(() => _progress = progress);
        }
      },
    );
    _contentTask = task;
    try {
      final results = await task.result;
      if (!mounted || runId != _contentRunId) return;
      final statuses = <String, ComparerFolderStatus>{
        for (final entry in _quickEntries)
          _pathKey(entry.relativePath): entry.status,
      };
      for (final result in results.entries) {
        statuses[_pathKey(result.key)] = result.value
            ? ComparerFolderStatus.identical
            : ComparerFolderStatus.different;
      }
      final updated = _recomputeFolderStatuses(statuses);
      setState(() => _entries = updated);
    } on ComparerCancelledException {
      if (mounted && runId == _contentRunId) {
        setState(() => _entries = _quickEntries);
      }
    } catch (error) {
      if (mounted && runId == _contentRunId) {
        setState(() {
          _entries = _quickEntries;
          _error = error;
        });
      }
    } finally {
      if (mounted && runId == _contentRunId) {
        setState(() => _comparingContent = false);
      }
    }
  }

  List<ComparerFolderEntry> _recomputeFolderStatuses(
    Map<String, ComparerFolderStatus> statuses,
  ) {
    final rows = _quickEntries.toList();
    final childrenByParent = <String, List<ComparerFolderEntry>>{};
    for (final row in rows) {
      final parent = _parentKey(row.relativePath);
      if (parent == null) continue;
      childrenByParent.putIfAbsent(parent, () => []).add(row);
    }
    final deepestFirst = rows.toList()
      ..sort((left, right) => right.depth.compareTo(left.depth));
    for (final folder in deepestFirst) {
      if (!folder.isDirectory ||
          folder.ambiguous ||
          folder.leftPath == null ||
          folder.rightPath == null) {
        continue;
      }
      final folderKey = _pathKey(folder.relativePath);
      final childStatuses = <ComparerFolderStatus>[
        for (final child
            in childrenByParent[folderKey] ?? const <ComparerFolderEntry>[])
          statuses[_pathKey(child.relativePath)] ?? child.status,
      ];
      if (childStatuses.isEmpty) continue;
      statuses[folderKey] = _combinedStatus(childStatuses);
    }
    return [
      for (final row in rows)
        row.copyWith(
          status: statuses[_pathKey(row.relativePath)] ?? row.status,
        ),
    ];
  }

  String _pathKey(String path) =>
      _options.ignoreCase ? path.toLowerCase() : path;

  String? _parentKey(String path) {
    final parent = _parent(path);
    return parent == null ? null : _pathKey(parent);
  }

  ComparerFolderStatus _combinedStatus(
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
    final left = childStatuses.contains(ComparerFolderStatus.newerLeft);
    final right = childStatuses.contains(ComparerFolderStatus.newerRight);
    if (left && right) return ComparerFolderStatus.different;
    if (left) return ComparerFolderStatus.newerLeft;
    if (right) return ComparerFolderStatus.newerRight;
    return ComparerFolderStatus.identical;
  }

  void _cancelContent() {
    _contentRunId++;
    _contentTask?.cancel();
    setState(() {
      _comparingContent = false;
      _entries = _quickEntries;
    });
  }

  Future<void> _saveReport() async {
    final csv = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Save comparison report'),
        content: const Text('Choose a report format.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Text'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('CSV'),
          ),
        ],
      ),
    );
    if (!mounted || csv == null) return;
    final destination = await widget.chooseReportFolder();
    if (!mounted || destination == null) return;
    setState(() => _savingReport = true);
    try {
      final task = widget.repository.saveFolderReport(
        destination,
        _entries,
        csv: csv,
      );
      _reportTask = task;
      final path = await task.result;
      if (mounted) _message('Report saved: $path');
    } catch (error) {
      if (mounted) _message('Could not save report: $error');
    } finally {
      if (mounted) {
        setState(() {
          _savingReport = false;
          _reportTask = null;
        });
      }
    }
  }

  List<ComparerFolderEntry> get _visibleEntries {
    final query = _searchController.text.trim().toLowerCase();
    final byPath = {for (final entry in _entries) entry.relativePath: entry};
    bool matches(ComparerFolderEntry entry) {
      final statusMatch = switch (_filter) {
        ComparerFolderFilter.all => true,
        ComparerFolderFilter.differences =>
          entry.status != ComparerFolderStatus.identical,
        ComparerFolderFilter.onlyLeft =>
          entry.status == ComparerFolderStatus.onlyLeft,
        ComparerFolderFilter.onlyRight =>
          entry.status == ComparerFolderStatus.onlyRight,
        ComparerFolderFilter.identical =>
          entry.status == ComparerFolderStatus.identical,
      };
      return statusMatch &&
          (query.isEmpty || entry.relativePath.toLowerCase().contains(query));
    }

    final included = <String>{};
    for (final entry in _entries.where(matches)) {
      included.add(entry.relativePath);
      var parent = _parent(entry.relativePath);
      while (parent != null && byPath.containsKey(parent)) {
        included.add(parent);
        parent = _parent(parent);
      }
    }
    return [
      for (final entry in _entries)
        if (included.contains(entry.relativePath) &&
            _ancestorsExpanded(entry.relativePath, byPath))
          entry,
    ];
  }

  bool _ancestorsExpanded(
    String path,
    Map<String, ComparerFolderEntry> byPath,
  ) {
    var parent = _parent(path);
    while (parent != null && byPath.containsKey(parent)) {
      if (!_expandedFolders.contains(parent)) return false;
      parent = _parent(parent);
    }
    return true;
  }

  void _toggleExpanded(ComparerFolderEntry entry) {
    setState(() {
      if (!_expandedFolders.add(entry.relativePath)) {
        _expandedFolders.remove(entry.relativePath);
      }
    });
  }

  void _openFilePair(ComparerFolderEntry entry) {
    if (entry.ambiguous) {
      _message(
        'This name is ambiguous with Ignore case enabled. Turn off Ignore case to compare it.',
      );
      return;
    }
    if (entry.isDirectory ||
        entry.leftPath == null ||
        entry.rightPath == null ||
        entry.status == ComparerFolderStatus.identical) {
      return;
    }
    TabsManager.instance.openComparerTab(
      left: ComparerSource.file(entry.leftPath!),
      right: ComparerSource.file(entry.rightPath!),
      autoCompare: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = _summary;
    final visible = _visibleEntries;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(child: SingleChildScrollView(child: _controls())),
          if (_scanning || _comparingContent) _progressPanel(),
          if (_error != null)
            ListTile(
              leading: const Icon(Icons.error_outline),
              title: const Text('Folder comparison failed'),
              subtitle: Text('$_error'),
              trailing: TextButton(
                onPressed: _scanning ? null : () => unawaited(_scan()),
                child: const Text('Retry'),
              ),
            ),
          if (_scanCancelled)
            const ListTile(
              dense: true,
              title: Text('Scan cancelled; showing partial results.'),
            ),
          if (summary != null) _summaryBar(summary),
          if (summary?.truncated == true)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(
                summary!.emittedEntryCount >= comparerFolderRowLimit
                    ? 'Showing the first ${summary.emittedEntryCount} entries.'
                    : 'Some entries were omitted by comparison limits.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (summary?.totalsComplete == false)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(
                'Maximum folder depth reached; size and count totals are partial.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          if (_entries.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: _scanning || _comparingContent
                        ? null
                        : () => unawaited(_runContent()),
                    icon: const Icon(Icons.manage_search),
                    label: const Text('Compare all content'),
                  ),
                  TextButton.icon(
                    onPressed:
                        _scanning || _comparingContent || _selectedRows.isEmpty
                        ? null
                        : () => unawaited(_runContent(selectedOnly: true)),
                    icon: const Icon(Icons.checklist),
                    label: const Text('Compare selected'),
                  ),
                  TextButton.icon(
                    onPressed: _savingReport || _scanning || _comparingContent
                        ? null
                        : () => unawaited(_saveReport()),
                    icon: _savingReport
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save_alt),
                    label: const Text('Save report'),
                  ),
                ],
              ),
            ),
          if (_scanning && _entries.isEmpty)
            const Expanded(child: Center(child: Text('Scanning folders…')))
          else if (_entries.isEmpty)
            Expanded(
              child: Center(
                child: Text(
                  _summary == null ? 'No entries yet.' : 'No entries to show.',
                ),
              ),
            )
          else
            Expanded(
              child: ListView.builder(
                itemCount: visible.length,
                itemBuilder: (context, index) => _entryRow(visible[index]),
              ),
            ),
        ],
      ),
    );
  }

  Widget _controls() => Card(
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: SegmentedButton<ComparerFolderMode>(
                  segments: const [
                    ButtonSegment(
                      value: ComparerFolderMode.quick,
                      label: Text('Quick'),
                    ),
                    ButtonSegment(
                      value: ComparerFolderMode.content,
                      label: Text('Content'),
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: _scanning || _comparingContent
                      ? null
                      : (selection) => unawaited(_setMode(selection.first)),
                ),
              ),
              const SizedBox(width: 8),
              DropdownButton<ComparerFolderFilter>(
                value: _filter,
                onChanged: (filter) {
                  if (filter != null) setState(() => _filter = filter);
                },
                items: const [
                  DropdownMenuItem(
                    value: ComparerFolderFilter.all,
                    child: Text('All'),
                  ),
                  DropdownMenuItem(
                    value: ComparerFolderFilter.differences,
                    child: Text('Differences'),
                  ),
                  DropdownMenuItem(
                    value: ComparerFolderFilter.onlyLeft,
                    child: Text('Only left'),
                  ),
                  DropdownMenuItem(
                    value: ComparerFolderFilter.onlyRight,
                    child: Text('Only right'),
                  ),
                  DropdownMenuItem(
                    value: ComparerFolderFilter.identical,
                    child: Text('Identical'),
                  ),
                ],
              ),
            ],
          ),
          TextField(
            controller: _searchController,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              isDense: true,
              prefixIcon: Icon(Icons.search),
              hintText: 'Search name',
            ),
          ),
          Wrap(
            spacing: 12,
            runSpacing: 0,
            children: [
              FilterChip(
                label: const Text('Include subfolders'),
                selected: _options.includeSubfolders,
                onSelected: (value) => unawaited(
                  _changeOptions(_copyOptions(includeSubfolders: value)),
                ),
              ),
              FilterChip(
                label: const Text('Ignore hidden'),
                selected: _options.ignoreHidden,
                onSelected: (value) => unawaited(
                  _changeOptions(_copyOptions(ignoreHidden: value)),
                ),
              ),
              FilterChip(
                label: const Text('Ignore case'),
                selected: _options.ignoreCase,
                onSelected: (value) =>
                    unawaited(_changeOptions(_copyOptions(ignoreCase: value))),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _excludeController,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: 'Exclude patterns',
                    hintText: '*.tmp, *.bak',
                  ),
                  onSubmitted: (_) => unawaited(_applyExcludePatterns()),
                ),
              ),
              IconButton(
                tooltip: 'Apply exclude patterns',
                onPressed: () => unawaited(_applyExcludePatterns()),
                icon: const Icon(Icons.check),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  ComparerFolderOptions _copyOptions({
    bool? includeSubfolders,
    bool? ignoreHidden,
    bool? ignoreCase,
    List<String>? excludePatterns,
  }) => ComparerFolderOptions(
    includeSubfolders: includeSubfolders ?? _options.includeSubfolders,
    ignoreHidden: ignoreHidden ?? _options.ignoreHidden,
    ignoreCase: ignoreCase ?? _options.ignoreCase,
    excludePatterns: excludePatterns ?? _options.excludePatterns,
  );

  Future<void> _applyExcludePatterns() {
    final patterns = _excludeController.text
        .split(RegExp(r'[,;\n]'))
        .map((pattern) => pattern.trim())
        .where((pattern) => pattern.isNotEmpty)
        .toList(growable: false);
    if (patterns.length > 8) {
      _message('Use at most 8 exclude patterns.');
      return Future<void>.value();
    }
    return _changeOptions(_copyOptions(excludePatterns: patterns));
  }

  Widget _progressPanel() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _progress == null
                    ? _scanning
                          ? 'Scanning both folders…'
                          : 'Comparing file content…'
                    : _progressText(_progress!),
              ),
              LinearProgressIndicator(value: _progress?.fraction),
            ],
          ),
        ),
        IconButton(
          tooltip: 'Cancel',
          onPressed: _scanning ? _scanTask?.cancel : _cancelContent,
          icon: const Icon(Icons.close),
        ),
      ],
    ),
  );

  String _progressText(ComparerProgress progress) {
    if (progress.totalBytes != null) {
      return '${_readableBytes(progress.completedBytes)} of '
          '${_readableBytes(progress.totalBytes!)} compared';
    }
    return '${progress.completedItems ?? 0} items scanned';
  }

  Widget _summaryBar(ComparerFolderScanSummary summary) {
    var identical = 0;
    var different = 0;
    var onlyLeft = 0;
    var onlyRight = 0;
    for (final entry in _entries) {
      switch (entry.status) {
        case ComparerFolderStatus.identical:
          identical++;
        case ComparerFolderStatus.onlyLeft:
          onlyLeft++;
        case ComparerFolderStatus.onlyRight:
          onlyRight++;
        case ComparerFolderStatus.different ||
            ComparerFolderStatus.newerLeft ||
            ComparerFolderStatus.newerRight:
          different++;
      }
    }
    return Card(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Wrap(
          spacing: 14,
          runSpacing: 6,
          children: [
            Text('Identical $identical'),
            Text('Different $different'),
            Text('Only left $onlyLeft'),
            Text('Only right $onlyRight'),
            Text(
              '${summary.totalsComplete ? 'Total' : 'Scanned'} size · '
              'Left ${_readableBytes(summary.leftSize)} · '
              'Right ${_readableBytes(summary.rightSize)}',
            ),
          ],
        ),
      ),
    );
  }

  Widget _entryRow(ComparerFolderEntry entry) {
    final colorScheme = Theme.of(context).colorScheme;
    final statusColor = switch (entry.status) {
      ComparerFolderStatus.identical => colorScheme.primary,
      ComparerFolderStatus.onlyLeft => colorScheme.tertiary,
      ComparerFolderStatus.onlyRight => colorScheme.secondary,
      ComparerFolderStatus.different => colorScheme.error,
      ComparerFolderStatus.newerLeft ||
      ComparerFolderStatus.newerRight => colorScheme.primary,
    };
    final leftSummary = entry.leftPath == null
        ? 'Left —'
        : 'Left ${_readableBytes(entry.leftSize ?? 0)} · '
              '${_formatModified(entry.leftModified)}';
    final rightSummary = entry.rightPath == null
        ? 'Right —'
        : 'Right ${_readableBytes(entry.rightSize ?? 0)} · '
              '${_formatModified(entry.rightModified)}';
    final isExpanded = _expandedFolders.contains(entry.relativePath);
    return Padding(
      padding: EdgeInsets.only(left: entry.depth * 12.0),
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
        leading: entry.isDirectory
            ? IconButton(
                tooltip: isExpanded ? 'Collapse folder' : 'Expand folder',
                onPressed: () => _toggleExpanded(entry),
                icon: Icon(
                  isExpanded ? Icons.expand_more : Icons.chevron_right,
                ),
              )
            : const Icon(Icons.insert_drive_file_outlined),
        title: Row(
          children: [
            Expanded(
              child: Text(
                entry.relativePath.split('/').last,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Text(
              _statusLabel(entry.status),
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: statusColor,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$leftSummary\n$rightSummary'),
            if (entry.isDirectory)
              Text(
                'Files ${entry.leftFileCount} / ${entry.rightFileCount} · '
                'Folders ${entry.leftFolderCount} / '
                '${entry.rightFolderCount}',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            if (entry.ambiguous)
              Text(
                'Ambiguous name under case-insensitive matching.',
                style: Theme.of(context).textTheme.labelSmall,
              ),
          ],
        ),
        trailing: Checkbox(
          value: _selectedRows.contains(entry.relativePath),
          onChanged: (selected) => setState(() {
            if (selected == true) {
              _selectedRows.add(entry.relativePath);
            } else {
              _selectedRows.remove(entry.relativePath);
            }
          }),
        ),
        onTap: entry.isDirectory
            ? () => _toggleExpanded(entry)
            : () => _openFilePair(entry),
      ),
    );
  }

  String _statusLabel(ComparerFolderStatus status) => switch (status) {
    ComparerFolderStatus.identical => 'Identical',
    ComparerFolderStatus.different => 'Different',
    ComparerFolderStatus.onlyLeft => 'Only left',
    ComparerFolderStatus.onlyRight => 'Only right',
    ComparerFolderStatus.newerLeft => 'Newer left',
    ComparerFolderStatus.newerRight => 'Newer right',
  };
}

String? _parent(String path) {
  final index = path.lastIndexOf('/');
  return index < 0 ? null : path.substring(0, index);
}

String _readableBytes(int bytes) {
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

String _formatModified(DateTime? date) => date?.toLocal().toString() ?? '—';
